import Foundation

/// Remote access through Cloudflare: a free quick tunnel (a random trycloudflare.com address, no
/// account), or the user's own named tunnel (their hostname, from a tunnel token). Both run
/// cloudflared, which Baymac downloads from Cloudflare the first time unless it's already installed.
final class Tunnel {
    enum Mode: String {
        case quick
        case custom
    }

    enum State: Equatable {
        case off
        case downloading
        case starting
        case running(url: String)
        case failed(String)

        var isActive: Bool {
            switch self {
            case .off, .failed: return false
            default: return true
            }
        }
    }

    static let shared = Tunnel()
    private let defaults = UserDefaults.standard
    private var process: Process?
    private var outputPipe: Pipe?
    private var stopping = false
    /// Called on the main queue.
    var onState: ((State) -> Void)?
    private(set) var state: State = .off {
        didSet {
            let state = state
            DispatchQueue.main.async { self.onState?(state) }
        }
    }

    var mode: Mode {
        get { Mode(rawValue: defaults.string(forKey: "tunnelMode") ?? "") ?? .quick }
        set { defaults.set(newValue.rawValue, forKey: "tunnelMode") }
    }

    /// The public hostname of the user's own tunnel, such as mac.example.com.
    var customHostname: String {
        get { defaults.string(forKey: "tunnelHostname") ?? "" }
        set { defaults.set(Self.cleanHostname(newValue), forKey: "tunnelHostname") }
    }

    /// The token of the user's own tunnel, from the Cloudflare dashboard. Kept in a private file.
    var customToken: String {
        get { (try? String(contentsOf: tokenFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        set {
            let value = Self.cleanToken(newValue)
            if value.isEmpty {
                try? FileManager.default.removeItem(at: tokenFile)
            } else {
                FileManager.default.createFile(atPath: tokenFile.path, contents: Data(value.utf8),
                                               attributes: [.posixPermissions: 0o600])
            }
        }
    }

    var isCustomConfigured: Bool { !customToken.isEmpty && !customHostname.isEmpty }

    private var tokenFile: URL { Paths.support.appendingPathComponent("cloudflare-tunnel-token") }
    private var pidFile: URL { Paths.support.appendingPathComponent("cloudflared.pid") }
    private var downloadedBinary: URL { Paths.support.appendingPathComponent("bin/cloudflared") }

    /// People paste the whole install command from the dashboard; keep only the token.
    static func cleanToken(_ text: String) -> String {
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).map(String.init)
        if let index = parts.firstIndex(of: "--token"), index + 1 < parts.count { return parts[index + 1] }
        return parts.last { $0.count > 40 } ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cleanHostname(_ text: String) -> String {
        var host = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://"] where host.lowercased().hasPrefix(prefix) { host = String(host.dropFirst(prefix.count)) }
        return host.split(separator: "/").first.map(String.init) ?? host
    }

    // MARK: Running

    func start(port: Int) {
        stop()
        stopping = false
        let mode = self.mode
        if mode == .custom, !isCustomConfigured {
            state = .failed("Add your Cloudflare tunnel token and hostname in Settings.")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let binary = try self.binary()
                guard !self.stopping else { return }
                try self.launch(binary: binary, port: port, mode: mode)
            } catch let error as ToolError {
                self.state = .failed(error.message)
            } catch {
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    func stop() {
        stopping = true
        if let process, process.isRunning { process.terminate() }
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        process = nil
        outputPipe = nil
        try? FileManager.default.removeItem(at: pidFile)
        state = .off
    }

    /// A cloudflared left behind by a crash would keep the old address open; end it.
    func cleanUpStale() {
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8), let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        try? FileManager.default.removeItem(at: pidFile)
        var buffer = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0, String(cString: buffer).hasSuffix("cloudflared") {
            kill(pid, SIGTERM)
        }
    }

    private func launch(binary: String, port: Int, mode: Mode) throws {
        state = .starting
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        var environment = ProcessInfo.processInfo.environment
        // A quick tunnel would pick up ~/.cloudflared/config.yml; give it a home of its own.
        let home = Paths.support.appendingPathComponent("cloudflared-home", isDirectory: true)
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        environment["HOME"] = home.path
        switch mode {
        case .quick:
            process.arguments = ["tunnel", "--no-autoupdate", "--url", "http://127.0.0.1:\(port)"]
        case .custom:
            // The token travels in the environment, not the arguments, so other processes can't read it.
            environment["TUNNEL_TOKEN"] = customToken
            process.arguments = ["tunnel", "--no-autoupdate", "run"]
        }
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        var log = ""
        let hostname = customHostname
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let text = String(decoding: data, as: UTF8.self)
            log = String((log + text).suffix(4000))
            if mode == .quick, case .starting = self.state,
               let range = log.range(of: #"https://[a-z0-9-]+\.trycloudflare\.com"#, options: .regularExpression) {
                self.state = .running(url: String(log[range]))
            }
            if mode == .custom, case .starting = self.state, log.contains("Registered tunnel connection") {
                self.state = .running(url: "https://\(hostname)")
            }
        }
        process.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async {
                guard let self, self.process === finished else { return }
                self.process = nil
                if self.stopping { return }
                let lastLine = log.split(separator: "\n").last { $0.contains("ERR") || $0.contains("error") }
                    .map { String($0).cell(limit: 160) } ?? "cloudflared stopped (exit \(finished.terminationStatus))."
                self.state = .failed(lastLine)
            }
        }
        try process.run()
        self.process = process
        self.outputPipe = pipe
        try? String(process.processIdentifier).write(to: pidFile, atomically: true, encoding: .utf8)
    }

    // MARK: cloudflared

    /// An installed cloudflared, else Cloudflare's signed release, downloaded once.
    private func binary() throws -> String {
        for path in ["/opt/homebrew/bin/cloudflared", "/usr/local/bin/cloudflared"]
        where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        if FileManager.default.isExecutableFile(atPath: downloadedBinary.path), Self.isSignedByCloudflare(downloadedBinary.path) {
            return downloadedBinary.path
        }
        state = .downloading
        let arch = Self.isAppleSilicon ? "arm64" : "amd64"
        guard let url = URL(string: "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-darwin-\(arch).tgz") else {
            throw ToolError("Bad download address.")
        }
        let archive = try download(url)
        defer { try? FileManager.default.removeItem(at: archive) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("baymac-cloudflared-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let untar = Apps.run("/usr/bin/tar", ["-xzf", archive.path, "-C", folder.path], timeout: 60)
        let extracted = folder.appendingPathComponent("cloudflared")
        guard untar.status == 0, FileManager.default.fileExists(atPath: extracted.path) else {
            throw ToolError("Couldn't unpack cloudflared.")
        }
        // Only run what Cloudflare signed.
        guard Self.isSignedByCloudflare(extracted.path) else {
            throw ToolError("The downloaded cloudflared isn't signed by Cloudflare, so Baymac won't run it.")
        }
        try FileManager.default.createDirectory(at: downloadedBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: downloadedBinary)
        try FileManager.default.moveItem(at: extracted, to: downloadedBinary)
        chmod(downloadedBinary.path, 0o755)
        return downloadedBinary.path
    }

    private func download(_ url: URL) throws -> URL {
        let done = DispatchSemaphore(value: 0)
        var saved: URL?
        var failure: String?
        let task = URLSession.shared.downloadTask(with: URLRequest(url: url, timeoutInterval: 120)) { file, response, error in
            defer { done.signal() }
            guard let file, (response as? HTTPURLResponse)?.statusCode == 200 else {
                failure = error?.localizedDescription ?? "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"
                return
            }
            let target = FileManager.default.temporaryDirectory.appendingPathComponent("cloudflared-\(UUID().uuidString).tgz")
            do {
                try FileManager.default.moveItem(at: file, to: target)
                saved = target
            } catch {
                failure = error.localizedDescription
            }
        }
        task.resume()
        done.wait()
        guard let saved else { throw ToolError("Couldn't download cloudflared: \(failure ?? "unknown error").") }
        return saved
    }

    static func isSignedByCloudflare(_ path: String) -> Bool {
        // Cloudflare Inc.'s Apple Developer team.
        let requirement = "anchor apple generic and certificate leaf[subject.OU] = \"68WVV388M8\""
        return Apps.run("/usr/bin/codesign", ["--verify", "--strict", "-R=\(requirement)", path], timeout: 30).status == 0
    }

    private static var isAppleSilicon: Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        // Also true for an Intel build running under Rosetta.
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
    }
}
