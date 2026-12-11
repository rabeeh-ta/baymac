import Foundation

/// Bundle and file locations Baymac keeps its state in.
enum Paths {
    /// ~/Library/Application Support/Baymac, created on first use, readable only by this user.
    static var support: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("Baymac", isDirectory: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
        }
        return url
    }
}

enum AppInfo {
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
    }
}

/// A tool failed in a way the agent can act on. The message goes back to it as the tool result.
struct ToolError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// What a tool returns: text blocks, JPEG images, and whether it failed.
struct ToolResult {
    var text: [String] = []
    var images: [Data] = []
    var isError = false

    init(_ text: String) { self.text = [text] }
    init(text: [String], images: [Data] = [], isError: Bool = false) {
        self.text = text
        self.images = images
        self.isError = isError
    }

    mutating func append(_ other: ToolResult) {
        text += other.text
        images += other.images
        isError = isError || other.isError
    }

    var mcpContent: [[String: Any]] {
        var content: [[String: Any]] = text.map { ["type": "text", "text": $0] }
        for image in images {
            content.append(["type": "image", "data": image.base64EncodedString(), "mimeType": "image/jpeg"])
        }
        if content.isEmpty { content.append(["type": "text", "text": "Done."]) }
        return content
    }
}

/// Tool arguments, as decoded from JSON.
struct Args {
    let raw: [String: Any]

    init(_ raw: [String: Any]) { self.raw = raw }

    func string(_ key: String) -> String? {
        if let value = raw[key] as? String { return value }
        if let number = raw[key] as? NSNumber, !isBool(number) { return number.stringValue }
        return nil
    }

    func nonEmpty(_ key: String) -> String? {
        guard let value = string(key)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    func require(_ key: String) throws -> String {
        guard let value = string(key), !value.isEmpty else { throw ToolError("Missing required argument \"\(key)\".") }
        return value
    }

    func double(_ key: String) -> Double? {
        if let number = raw[key] as? NSNumber, !isBool(number) { return number.doubleValue }
        if let text = raw[key] as? String { return Double(text) }
        return nil
    }

    func int(_ key: String) -> Int? { double(key).map { Int($0.rounded()) } }

    func bool(_ key: String) -> Bool? {
        if let number = raw[key] as? NSNumber { return number.boolValue }
        if let text = raw[key] as? String { return ["true", "1", "yes"].contains(text.lowercased()) }
        return nil
    }

    /// A list of numbers, such as [x, y] or [x0, y0, x1, y1].
    func numbers(_ key: String, count: Int) throws -> [Double]? {
        guard let value = raw[key] else { return nil }
        var items: [Any] = []
        if let array = value as? [Any] {
            items = array
        } else if let text = value as? String {
            items = text.split(whereSeparator: { $0 == "," || $0 == " " }).map { String($0) }
        }
        let numbers = items.compactMap { item -> Double? in
            if let number = item as? NSNumber { return number.doubleValue }
            if let text = item as? String { return Double(text) }
            return nil
        }
        guard numbers.count == count, items.count == count else {
            throw ToolError("\"\(key)\" must be \(count) numbers, like \(count == 2 ? "[640, 400]" : "[100, 100, 400, 300]").")
        }
        return numbers
    }

    func object(_ key: String) -> [String: Any]? { raw[key] as? [String: Any] }
    func array(_ key: String) -> [Any]? { raw[key] as? [Any] }

    private func isBool(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }
}

enum JSON {
    static func encode(_ value: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
    }

    static func decode(_ data: Data) -> Any? {
        try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }
}

extension String {
    /// One line, at most `limit` characters, for a table cell.
    func cell(limit: Int = 100) -> String {
        var text = replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\r\n", with: "⏎")
            .replacingOccurrences(of: "\n", with: "⏎")
            .replacingOccurrences(of: "\r", with: "⏎")
            .trimmingCharacters(in: .whitespaces)
        if text.count > limit { text = String(text.prefix(limit)) + "…" }
        return text
    }

    /// Long output keeps its start and end.
    func clipped(head: Int = 20_000, tail: Int = 8_000) -> String {
        guard count > head + tail else { return self }
        return String(prefix(head)) + "\n…[\(count - head - tail) characters cut]…\n" + String(suffix(tail))
    }
}

func delay(_ seconds: TimeInterval) {
    Thread.sleep(forTimeInterval: seconds)
}

/// Runs work on the main thread and waits for it, for AppKit state such as screens and the pasteboard.
func onMain<T>(_ work: () -> T) -> T {
    Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
}

/// Compares secrets in time that doesn't depend on where they differ.
func constantTimeEquals(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8)
    let y = Array(b.utf8)
    var difference = UInt8(x.count == y.count ? 0 : 1)
    for index in 0..<max(x.count, y.count) {
        let left = index < x.count ? x[index] : 0
        let right = index < y.count ? y[index] : 0
        difference |= left ^ right
    }
    return difference == 0
}
