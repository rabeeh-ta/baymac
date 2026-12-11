import Foundation
import Network

struct HTTPRequest {
    let method: String
    /// The path without its query string, such as /mcp.
    let path: String
    let query: [String: String]
    /// Header names in lower case.
    let headers: [String: String]
    let body: Data
}

struct HTTPResponse {
    var status: Int
    var headers: [(String, String)] = []
    var body = Data()

    static func json(_ status: Int, _ value: Any, headers: [(String, String)] = []) -> HTTPResponse {
        HTTPResponse(status: status, headers: [("Content-Type", "application/json")] + headers, body: JSON.encode(value))
    }

    static func text(_ status: Int, _ text: String, headers: [(String, String)] = []) -> HTTPResponse {
        HTTPResponse(status: status, headers: [("Content-Type", "text/plain; charset=utf-8")] + headers,
                     body: Data(text.utf8))
    }
}

/// A small HTTP/1.1 server on Network.framework: enough for MCP's Streamable HTTP transport, with no
/// dependencies. Requests on one connection are answered in order.
final class HTTPServer {
    enum State: Equatable {
        case stopped
        case starting
        case ready
        case failed(String)
    }

    typealias Handler = (HTTPRequest, @escaping (HTTPResponse) -> Void) -> Void

    private let queue = DispatchQueue(label: "baymac.http")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: HTTPConnection] = [:]
    private let handler: Handler
    /// Called on the main queue.
    var onState: ((State) -> Void)?

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func start(port: Int, localOnly: Bool) {
        queue.async { self.startOnQueue(port: port, localOnly: localOnly) }
    }

    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            for connection in self.connections.values { connection.close() }
            self.connections.removeAll()
            self.report(.stopped)
        }
    }

    private func startOnQueue(port: Int, localOnly: Bool) {
        listener?.cancel()
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            return report(.failed("Port \(port) isn't valid."))
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        do {
            let listener: NWListener
            if localOnly {
                parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
                listener = try NWListener(using: parameters)
            } else {
                listener = try NWListener(using: parameters, on: nwPort)
            }
            self.listener = listener
            report(.starting)
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, listener === self.listener else { return }
                switch state {
                case .ready: self.report(.ready)
                case .failed(let error):
                    listener.cancel()
                    self.listener = nil
                    self.report(.failed(Self.describe(error, port: port)))
                case .waiting(let error):
                    self.report(.failed(Self.describe(error, port: port)))
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
        } catch {
            report(.failed(Self.describe(error, port: port)))
        }
    }

    private static func describe(_ error: Error, port: Int) -> String {
        if case let NWError.posix(code) = error, code == .EADDRINUSE {
            return "Port \(port) is already in use. Pick another port in Settings."
        }
        return error.localizedDescription
    }

    private func accept(_ connection: NWConnection) {
        let wrapper = HTTPConnection(connection: connection, queue: queue, handler: handler)
        let key = ObjectIdentifier(wrapper)
        connections[key] = wrapper
        wrapper.onClose = { [weak self] in self?.connections[key] = nil }
        wrapper.start()
    }

    private func report(_ state: State) {
        DispatchQueue.main.async { self.onState?(state) }
    }
}

private final class HTTPConnection {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let handler: HTTPServer.Handler
    private var buffer = Data()
    private var busy = false
    private var closed = false
    /// The client stopped sending; close once the request in progress is answered.
    private var peerFinished = false
    private var idleTimer: DispatchWorkItem?
    var onClose: (() -> Void)?

    private static let maxHeaderBytes = 64 * 1024
    private static let maxBodyBytes = 32 * 1024 * 1024
    private static let idleSeconds: TimeInterval = 300

    init(connection: NWConnection, queue: DispatchQueue, handler: @escaping HTTPServer.Handler) {
        self.connection = connection
        self.queue = queue
        self.handler = handler
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        connection.start(queue: queue)
        resetIdleTimer()
        receive()
    }

    func close() {
        guard !closed else { return }
        closed = true
        idleTimer?.cancel()
        connection.cancel()
        onClose?()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.resetIdleTimer()
            }
            self.processBuffer()
            if isComplete || error != nil {
                // The client finished sending; let a request in progress answer first.
                self.peerFinished = true
                if !self.busy { self.close() }
                return
            }
            self.receive()
        }
    }

    private func resetIdleTimer() {
        idleTimer?.cancel()
        let timer = DispatchWorkItem { [weak self] in
            guard let self, !self.busy else { return }
            self.close()
        }
        idleTimer = timer
        queue.asyncAfter(deadline: .now() + Self.idleSeconds, execute: timer)
    }

    private func processBuffer() {
        guard !busy, !closed else { return }
        let parsed: ParseResult
        do {
            parsed = try parse()
        } catch let error as ParseError {
            send(.text(error.status, error.message), keepAlive: false)
            return
        } catch {
            return close()
        }
        guard case let .request(request, keepAlive) = parsed else { return }
        busy = true
        handler(request) { [weak self] response in
            guard let self else { return }
            self.queue.async {
                self.busy = false
                let stayOpen = keepAlive && !self.peerFinished
                self.send(response, keepAlive: stayOpen)
                if stayOpen { self.processBuffer() }
            }
        }
    }

    private func send(_ response: HTTPResponse, keepAlive: Bool) {
        guard !closed else { return }
        var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
        var names = Set<String>()
        for (name, value) in response.headers {
            names.insert(name.lowercased())
            head += "\(name): \(value)\r\n"
        }
        head += "Content-Length: \(response.body.count)\r\n"
        if !names.contains("connection") { head += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n" }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(response.body)
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            if !keepAlive { self.queue.async { self.close() } }
        })
        resetIdleTimer()
    }

    // MARK: Parsing

    private enum ParseResult {
        case incomplete
        case request(HTTPRequest, keepAlive: Bool)
    }

    private struct ParseError: Error {
        let status: Int
        let message: String
    }

    private func parse() throws -> ParseResult {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = buffer.range(of: separator) else {
            if buffer.count > Self.maxHeaderBytes { throw ParseError(status: 431, message: "Headers too large") }
            return .incomplete
        }
        guard let head = String(data: buffer[buffer.startIndex..<headerEnd.lowerBound], encoding: .utf8) else {
            throw ParseError(status: 400, message: "Bad request")
        }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count >= 2 else { throw ParseError(status: 400, message: "Bad request line") }
        let method = String(requestLine[0]).uppercased()
        let target = String(requestLine[1])
        let version = requestLine.count > 2 ? String(requestLine[2]) : "HTTP/1.0"
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = headers[name].map { "\($0), \(value)" } ?? value
        }

        let bodyStart = headerEnd.upperBound
        var body = Data()
        var consumedEnd = bodyStart
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            guard let (decoded, end) = try decodeChunked(from: bodyStart) else { return .incomplete }
            body = decoded
            consumedEnd = end
        } else {
            let length = Int(headers["content-length"] ?? "0") ?? -1
            guard length >= 0 else { throw ParseError(status: 400, message: "Bad Content-Length") }
            guard length <= Self.maxBodyBytes else { throw ParseError(status: 413, message: "Body too large") }
            guard buffer.distance(from: bodyStart, to: buffer.endIndex) >= length else { return .incomplete }
            consumedEnd = buffer.index(bodyStart, offsetBy: length)
            body = Data(buffer[bodyStart..<consumedEnd])
        }
        buffer = Data(buffer[consumedEnd...])

        let connectionHeader = headers["connection"]?.lowercased() ?? ""
        let keepAlive = version == "HTTP/1.1" ? !connectionHeader.contains("close") : connectionHeader.contains("keep-alive")
        let (path, query) = Self.splitTarget(target)
        return .request(HTTPRequest(method: method, path: path, query: query, headers: headers, body: body),
                        keepAlive: keepAlive)
    }

    /// The decoded body and the index after it, or nil when more data is needed.
    private func decodeChunked(from start: Data.Index) throws -> (Data, Data.Index)? {
        var index = start
        var body = Data()
        let crlf = Data("\r\n".utf8)
        while true {
            guard let lineEnd = buffer.range(of: crlf, in: index..<buffer.endIndex) else { return nil }
            let sizeText = String(data: buffer[index..<lineEnd.lowerBound], encoding: .ascii)?
                .split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            guard let size = Int(sizeText, radix: 16) else { throw ParseError(status: 400, message: "Bad chunk") }
            index = lineEnd.upperBound
            if size == 0 {
                // Skip any trailers up to the blank line.
                while true {
                    guard let end = buffer.range(of: crlf, in: index..<buffer.endIndex) else { return nil }
                    let isBlank = end.lowerBound == index
                    index = end.upperBound
                    if isBlank { return (body, index) }
                }
            }
            guard body.count + size <= Self.maxBodyBytes else { throw ParseError(status: 413, message: "Body too large") }
            guard buffer.distance(from: index, to: buffer.endIndex) >= size + 2 else { return nil }
            let chunkEnd = buffer.index(index, offsetBy: size)
            body.append(buffer[index..<chunkEnd])
            index = buffer.index(chunkEnd, offsetBy: 2)
        }
    }

    private static func splitTarget(_ target: String) -> (String, [String: String]) {
        guard let components = URLComponents(string: target) else { return (target, [:]) }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] { query[item.name] = item.value ?? "" }
        let path = components.path.isEmpty ? "/" : components.path
        return (path, query)
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }
}
