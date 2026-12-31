// Runs one Baymac tool from the command line, for development: baymac-cli <tool> '<json arguments>'.
// Images are written next to the given output prefix. It uses the terminal's own permissions.
import AppKit

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    print("usage: baymac-cli <tool> [json] [image-prefix]")
    exit(2)
}
let registry = ToolRegistry()
if arguments[1] == "--render", arguments.count >= 5 {
    // baymac-cli --render onboarding|settings <page> <out.png> [dark]
    _ = NSApplication.shared
    let app = AppController()
    let window: NSWindow
    if arguments[2] == "onboarding" {
        let guide = Onboarding(app: app) {}
        guide.prepareSnapshot(page: Int(arguments[3]) ?? 0)
        window = guide.window
    } else {
        let settings = SettingsWindow(app: app) {}
        settings.prepareSnapshot(tab: Int(arguments[3]) ?? 0)
        window = settings.window
    }
    window.appearance = NSAppearance(named: arguments.count > 5 ? .darkAqua : .aqua)
    guard let view = window.contentView else { exit(1) }
    view.layoutSubtreeIfNeeded()
    let frame = window.frame
    let full = NSView(frame: NSRect(origin: .zero, size: frame.size))
    _ = full
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
    view.cacheDisplay(in: view.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: arguments[4]))
    print("rendered \(Int(view.bounds.width))x\(Int(view.bounds.height)) -> \(arguments[4])")
    exit(0)
}
if arguments[1] == "--serve" {
    // baymac-cli --serve <port>: the real MCP server, with this terminal's permissions, for testing agents.
    let port = Int(arguments.count > 2 ? arguments[2] : "47900") ?? 47900
    let mcp = MCPServer(tools: registry)
    mcp.onActivity = { activity in print("[call] \(activity.tool) \(activity.summary)") }
    let http = HTTPServer { request, respond in mcp.handle(request, respond: respond) }
    http.onState = { state in print("[server] \(state)") }
    http.start(port: port, localOnly: true)
    RunLoop.main.run()
}
if arguments[1] == "--list" {
    for tool in registry.definitions(allowScripts: true) { print(tool["name"] ?? "") }
    exit(0)
}
let json = arguments.count > 2 ? arguments[2] : "{}"
let prefix = arguments.count > 3 ? arguments[3] : "/tmp/baymac-cli"
let parsed = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
let started = Date()
registry.call(arguments[1], arguments: parsed, caller: .local) { result in
    for text in result.text { print(text) }
    for (index, image) in result.images.enumerated() {
        let path = "\(prefix)-\(index).jpg"
        try? image.write(to: URL(fileURLWithPath: path))
        print("[image \(image.count / 1024) KB -> \(path)]")
    }
    print(String(format: "[isError=%@ in %.2fs]", result.isError ? "true" : "false", Date().timeIntervalSince(started)))
    exit(0)
}
// Tools hop to the main thread for AppKit state, so keep it running.
RunLoop.main.run()
