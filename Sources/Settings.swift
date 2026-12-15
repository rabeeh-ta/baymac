import Foundation
import Security

/// Baymac's preferences, and the access token agents connect with.
final class Settings {
    static let shared = Settings()
    private let defaults = UserDefaults.standard
    static let defaultPort = 47823

    private init() {}

    var port: Int {
        get {
            let saved = defaults.integer(forKey: "port")
            return (1024...65535).contains(saved) ? saved : Self.defaultPort
        }
        set { defaults.set(newValue, forKey: "port") }
    }

    /// Whether the server was on when Baymac last quit, so it comes back the same way.
    var serverOn: Bool {
        get { defaults.bool(forKey: "serverOn") }
        set { defaults.set(newValue, forKey: "serverOn") }
    }

    var tunnelOn: Bool {
        get { defaults.bool(forKey: "tunnelOn") }
        set { defaults.set(newValue, forKey: "tunnelOn") }
    }

    /// Listen on every network interface instead of only this Mac.
    var allowNetwork: Bool {
        get { defaults.bool(forKey: "allowNetwork") }
        set { defaults.set(newValue, forKey: "allowNetwork") }
    }

    /// The run_shell and run_applescript tools. On unless turned off.
    var allowScripts: Bool {
        get { !defaults.bool(forKey: "disableScripts") }
        set { defaults.set(!newValue, forKey: "disableScripts") }
    }

    /// The blue Baymac pointer that shows where an agent clicks. On unless turned off.
    var showAgentCursor: Bool {
        get { !defaults.bool(forKey: "hideAgentCursor") }
        set { defaults.set(!newValue, forKey: "hideAgentCursor") }
    }

    var hasLaunched: Bool {
        get { defaults.bool(forKey: "hasLaunched") }
        set { defaults.set(newValue, forKey: "hasLaunched") }
    }

    // MARK: Token

    private var tokenFile: URL { Paths.support.appendingPathComponent("token") }
    private var cachedToken: String?

    /// The bearer token agents send. Made on first use and kept in a file only this user can read.
    var token: String {
        if let cachedToken { return cachedToken }
        if let saved = try? String(contentsOf: tokenFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), saved.count >= 32 {
            cachedToken = saved
            return saved
        }
        return regenerateToken()
    }

    @discardableResult
    func regenerateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            bytes = (0..<32).map { _ in UInt8.random(in: 0...255) }
        }
        let encoded = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let token = "bm_" + encoded
        FileManager.default.createFile(atPath: tokenFile.path, contents: Data(token.utf8),
                                       attributes: [.posixPermissions: 0o600])
        cachedToken = token
        return token
    }
}
