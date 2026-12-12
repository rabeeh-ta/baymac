import AppKit
import ServiceManagement

/// Addresses agents connect to, and ready-to-paste setup for common clients.
enum Connection {
    enum Place: String, CaseIterable {
        case local, network, remote

        var label: String {
            switch self {
            case .local: return "This Mac"
            case .network: return "Local network"
            case .remote: return "Internet (tunnel)"
            }
        }
    }

    static func base(_ place: Place) -> String? {
        let port = Settings.shared.port
        switch place {
        case .local: return "http://127.0.0.1:\(port)"
        case .network:
            guard Settings.shared.allowNetwork, let ip = lanAddress() else { return nil }
            return "http://\(ip):\(port)"
        case .remote:
            if case let .running(url) = Tunnel.shared.state { return url }
            return nil
        }
    }

    static func endpoint(_ place: Place) -> String? { base(place).map { $0 + "/mcp" } }

    /// The best address to show: the tunnel when it's up, else this Mac.
    static var preferredPlace: Place { base(.remote) != nil ? .remote : .local }

    enum Client: String, CaseIterable {
        case claudeCode = "Claude Code"
        case codex = "Codex"
        case json = "JSON (Cursor, VS Code, others)"
        case urlWithToken = "URL with token (Claude.ai, ChatGPT)"
    }

    static func snippet(_ client: Client, place: Place, hideToken: Bool = false) -> String? {
        guard let url = endpoint(place) else { return nil }
        let token = hideToken ? "••••••••" : Settings.shared.token
        switch client {
        case .claudeCode:
            return "claude mcp add --scope user --transport http baymac \(url) --header \"Authorization: Bearer \(token)\""
        case .codex:
            return """
            [mcp_servers.baymac]
            url = "\(url)"
            http_headers = { "Authorization" = "Bearer \(token)" }
            """
        case .json:
            let object: [String: Any] = ["mcpServers": ["baymac": [
                "type": "http", "url": url, "headers": ["Authorization": "Bearer \(token)"],
            ]]]
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
            return String(decoding: data, as: UTF8.self)
        case .urlWithToken:
            return "\(url)/\(token)"
        }
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// The Mac's IPv4 address on Wi-Fi or Ethernet.
    static func lanAddress() -> String? {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return nil }
        defer { freeifaddrs(pointer) }
        var candidates: [(String, String)] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = entry.pointee
            guard let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  (interface.ifa_flags & UInt32(IFF_UP)) != 0, (interface.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            candidates.append((String(cString: interface.ifa_name), String(cString: host)))
        }
        return candidates.first { $0.0.hasPrefix("en") }?.1 ?? candidates.first?.1
    }
}

/// macOS permissions Baymac needs, and where to grant them.
enum Permissions {
    static var accessibility: Bool { AXIsProcessTrusted() }
    static var screenRecording: Bool { CGPreflightScreenCaptureAccess() }
    static var allGranted: Bool { accessibility && screenRecording }

    static func requestAccessibility() {
        // Adds Baymac to the list, so the person only has to switch it on.
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }

    private static let screenRequestKey = "screenRecordingRequestedAt"

    static func requestScreenRecording() {
        UserDefaults.standard.set(Date(), forKey: screenRequestKey)
        if !CGRequestScreenCaptureAccess() {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
    }

    /// Asked for Screen Recording in the last half hour and not seeing it yet. macOS only gives
    /// it to a fresh launch, so Baymac has to be reopened after the switch goes on.
    static var awaitingScreenRestart: Bool {
        guard !screenRecording, let asked = UserDefaults.standard.object(forKey: screenRequestKey) as? Date else { return false }
        return Date().timeIntervalSince(asked) < 30 * 60
    }

    static func forgetScreenRequest() {
        UserDefaults.standard.removeObject(forKey: screenRequestKey)
    }

    static var isModernSettings: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 13, minorVersion: 0, patchVersion: 0))
    }
}

/// Open at login, on macOS 13 and later.
enum LoginItem {
    static var isAvailable: Bool {
        if #available(macOS 13.0, *) { return true }
        return false
    }

    static var isEnabled: Bool {
        if #available(macOS 13.0, *) { return SMAppService.mainApp.status == .enabled }
        return false
    }

    static func set(_ enabled: Bool) {
        guard #available(macOS 13.0, *) else { return }
        if enabled { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
    }
}
