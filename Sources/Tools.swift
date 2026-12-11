import AppKit

/// Every tool Baymac offers, their JSON schemas, and where they run. Tools that touch the screen run
/// one at a time on one queue, as a person has one pointer; scripts run beside them.
final class ToolRegistry {
    struct Tool {
        let name: String
        let title: String
        let description: String
        let properties: [String: Any]
        let required: [String]
        let readOnly: Bool
        /// run_shell and run_applescript, which Settings can turn off.
        let isScript: Bool
        let run: (Args) throws -> ToolResult
    }

    private var tools: [Tool] = []
    private var byName: [String: Tool] = [:]
    private let controlQueue = DispatchQueue(label: "baymac.control", qos: .userInitiated)
    private let scriptQueue = DispatchQueue(label: "baymac.scripts", qos: .userInitiated, attributes: .concurrent)
    private let epochLock = NSLock()
    private var epoch = 0

    init() {
        tools = makeTools()
        for tool in tools { byName[tool.name] = tool }
    }

    func definitions(allowScripts: Bool) -> [[String: Any]] {
        tools.filter { allowScripts || !$0.isScript }.map { tool in
            [
                "name": tool.name,
                "title": tool.title,
                "description": tool.description,
                "inputSchema": ["type": "object", "properties": tool.properties, "required": tool.required] as [String: Any],
                "annotations": ["title": tool.title, "readOnlyHint": tool.readOnly, "destructiveHint": !tool.readOnly,
                                "openWorldHint": tool.isScript] as [String: Any],
            ]
        }
    }

    func has(_ name: String, allowScripts: Bool) -> Bool {
        guard let tool = byName[name] else { return false }
        return allowScripts || !tool.isScript
    }

    /// Stops a running batch before its next step, for when the server turns off.
    func cancelRunning() {
        epochLock.lock()
        epoch += 1
        epochLock.unlock()
    }

    private var currentEpoch: Int {
        epochLock.lock()
        defer { epochLock.unlock() }
        return epoch
    }

    func call(_ name: String, arguments: [String: Any], completion: @escaping (ToolResult) -> Void) {
        guard let tool = byName[name] else { return completion(ToolResult(text: ["Unknown tool \(name)."], isError: true)) }
        let queue = tool.isScript ? scriptQueue : controlQueue
        queue.async { completion(self.runNow(tool, Args(arguments))) }
    }

    private func runNow(_ tool: Tool, _ args: Args) -> ToolResult {
        if tool.isScript, !Settings.shared.allowScripts {
            return ToolResult(text: ["\(tool.name) is turned off in Baymac's settings."], isError: true)
        }
        do {
            return try tool.run(args)
        } catch let error as ToolError {
            return ToolResult(text: [error.message], isError: true)
        } catch {
            return ToolResult(text: ["\(error)"], isError: true)
        }
    }

    // MARK: Schema helpers

    private static func string(_ description: String, values: [String]? = nil) -> [String: Any] {
        var schema: [String: Any] = ["type": "string", "description": description]
        if let values { schema["enum"] = values }
        return schema
    }

    private static func integer(_ description: String, minimum: Int? = nil, maximum: Int? = nil) -> [String: Any] {
        var schema: [String: Any] = ["type": "integer", "description": description]
        if let minimum { schema["minimum"] = minimum }
        if let maximum { schema["maximum"] = maximum }
        return schema
    }

    private static func number(_ description: String) -> [String: Any] { ["type": "number", "description": description] }
    private static func boolean(_ description: String) -> [String: Any] { ["type": "boolean", "description": description] }

    private static func point(_ description: String) -> [String: Any] {
        ["type": "array", "items": ["type": "number"], "minItems": 2, "maxItems": 2, "description": description]
    }

    private static let nodeID = string("An element id from get_ui_state or find_elements, such as e12.")
    private static let appArgument = string("App name, bundle id or pid. Default: the frontmost app.")
    private static let coordinate = point("[x, y] in pixels of the latest screenshot (the same pixels as get_ui_state bounds).")
    private static let modifiers = string("Keys to hold, such as \"shift\" or \"cmd+option\".")

    // MARK: Tools

    private func makeTools() -> [Tool] {
        let ui = AXUI.shared
        let screen = Screen.shared
        return [
            Tool(name: "get_ui_state", title: "Get UI state",
                 description: "See an app: a compact table of its windows and controls from the accessibility tree, with an id per element "
                    + "(e12), its role, name, value, bounds (x,y,w,h in screenshot pixels), flags and actions. Indentation shows nesting. "
                    + "Also lists the menu bar and which element has keyboard focus. Start here. Act on elements with click, set_value or "
                    + "perform_action by id. Set include_screenshot=true to also see the display, with element ids drawn on it; use that "
                    + "for images, canvases and custom-drawn apps the tree doesn't describe.",
                 properties: [
                    "app": Self.appArgument,
                    "include_screenshot": Self.boolean("Also return a screenshot of the display. Default false."),
                    "annotate": Self.boolean("With include_screenshot: draw element boxes and ids on it. Default true."),
                    "include_menu_bar": Self.boolean("List every menu and menu item of the app's menu bar. Default false (top-level menus only)."),
                    "include_offscreen": Self.boolean("Include elements scrolled out of view. Default false."),
                    "max_nodes": Self.integer("Most elements to list. Default 400.", minimum: 20, maximum: 5000),
                 ],
                 required: [], readOnly: true, isScript: false) { args in
                let app = try Apps.resolve(args.nonEmpty("app"))
                var options = AXUI.Options()
                options.includeMenuBar = args.bool("include_menu_bar") ?? false
                options.includeOffscreen = args.bool("include_offscreen") ?? false
                options.maxNodes = min(max(args.int("max_nodes") ?? 400, 20), 5000)
                let snapshot = try ui.snapshot(app: app, options: options)
                var result = ToolResult(ui.render(snapshot))
                if args.bool("include_screenshot") == true {
                    let annotations = (args.bool("annotate") ?? true) ? ui.annotations(snapshot) : []
                    do {
                        result.images.append(try screen.screenshot(snapshot.mapping, annotations: annotations))
                    } catch let error as ToolError {
                        result.text.append("(No screenshot: \(error.message))")
                    }
                }
                return result
            },

            Tool(name: "find_elements", title: "Find elements",
                 description: "Search an app's whole accessibility tree, menus and offscreen parts included, for elements whose name or "
                    + "value contains the text (case-insensitive). Optionally filter by role (button, textField, menuItem, link, checkBox…). "
                    + "Returns rows like get_ui_state, with the nearest named ancestor in the last column.",
                 properties: [
                    "query": Self.string("Text to look for. Empty matches every element of the role."),
                    "role": Self.string("Only this role, such as button or menuItem."),
                    "app": Self.appArgument,
                    "max_results": Self.integer("Default 30.", minimum: 1, maximum: 500),
                 ],
                 required: ["query"], readOnly: true, isScript: false) { args in
                let app = try Apps.resolve(args.nonEmpty("app"))
                let limit = min(max(args.int("max_results") ?? 30, 1), 500)
                let snapshot = try ui.find(app: app, query: args.string("query") ?? "", role: args.nonEmpty("role"), limit: limit)
                return ToolResult(ui.render(snapshot, indent: false, withContext: true))
            },

            Tool(name: "get_element", title: "Get element details",
                 description: "Every accessibility attribute of one element, with full untruncated values (long text, URLs, "
                    + "selected text), its parent and children ids, and its actions with descriptions.",
                 properties: ["node_id": Self.nodeID], required: ["node_id"], readOnly: true, isScript: false) { args in
                ToolResult(try ui.describe(try args.require("node_id")))
            },

            Tool(name: "screenshot", title: "Screenshot",
                 description: "Take a screenshot of the current display (the one with the frontmost window). Coordinates you send to "
                    + "click, scroll and drag are pixels of the latest screenshot. Pass display to look at another monitor.",
                 properties: [
                    "display": Self.string("A display name from list_apps, or \"auto\" to follow the frontmost window again."),
                 ],
                 required: [], readOnly: true, isScript: false) { args in
                if let name = args.nonEmpty("display") {
                    if name.lowercased() == "auto" {
                        screen.pin(nil)
                    } else {
                        let displays = screen.displays()
                        guard let display = displays.first(where: { $0.name.lowercased() == name.lowercased() })
                                ?? displays.first(where: { $0.name.lowercased().contains(name.lowercased()) }) else {
                            throw ToolError("No display \"\(name)\". Displays: \(displays.map(\.name).joined(separator: ", ")).")
                        }
                        screen.pin(display)
                    }
                }
                let mapping = screen.currentMapping()
                let image = try screen.screenshot(mapping)
                var text = "Screenshot of \(mapping.description)."
                let pointer = mapping.imagePoint(Input.cursor)
                text += " Pointer at (\(Int(pointer.x)), \(Int(pointer.y)))."
                if let front = onMain({ NSWorkspace.shared.frontmostApplication?.localizedName }) { text += " Frontmost app: \(front)." }
                let others = screen.displays().filter { $0.id != mapping.display.id }.map(\.name)
                if !others.isEmpty { text += " Other displays: \(others.joined(separator: ", "))." }
                return ToolResult(text: [text], images: [image])
            },

            Tool(name: "zoom", title: "Zoom",
                 description: "A closer, sharper look at part of the latest screenshot, for small text and icons. Coordinates for "
                    + "later clicks still refer to the full screenshot.",
                 properties: ["region": ["type": "array", "items": ["type": "number"], "minItems": 4, "maxItems": 4,
                                         "description": "[x0, y0, x1, y1] in pixels of the latest screenshot."] as [String: Any]],
                 required: ["region"], readOnly: true, isScript: false) { args in
                guard let region = try args.numbers("region", count: 4) else { throw ToolError("zoom needs region [x0, y0, x1, y1].") }
                let mapping = screen.mappingForInput()
                let a = mapping.screenPoint(min(region[0], region[2]), min(region[1], region[3]))
                let b = mapping.screenPoint(max(region[0], region[2]), max(region[1], region[3]))
                let rect = CGRect(x: a.x, y: a.y, width: max(b.x - a.x, 8), height: max(b.y - a.y, 8))
                let (image, size) = try screen.zoom(rect: rect)
                return ToolResult(text: ["Zoomed view (\(Int(size.width))x\(Int(size.height))). Click coordinates still refer to the full screenshot."],
                                  images: [image])
            },

            Tool(name: "click", title: "Click",
                 description: "Click an element by node_id, or a point by coordinate. With node_id and a plain left click, Baymac presses "
                    + "the control through accessibility (works even when it's covered); otherwise it moves the pointer and clicks. "
                    + "Use clicks=2 to double-click, button=right for a context menu.",
                 properties: [
                    "node_id": Self.nodeID,
                    "coordinate": Self.coordinate,
                    "button": Self.string("Default left.", values: ["left", "right", "middle"]),
                    "clicks": Self.integer("1, 2 or 3. Default 1.", minimum: 1, maximum: 3),
                    "modifiers": Self.modifiers,
                    "method": Self.string("auto (default): accessibility press when possible. mouse: always a real pointer click.",
                                          values: ["auto", "press", "mouse"]),
                 ],
                 required: [], readOnly: false, isScript: false) { args in
                try Input.requireTrusted()
                let button: CGMouseButton
                switch args.string("button") ?? "left" {
                case "right": button = .right
                case "middle": button = .center
                default: button = .left
                }
                let clicks = min(max(args.int("clicks") ?? 1, 1), 3)
                let modifiers = try Self.modifiers(args.string("modifiers"))
                let method = args.string("method") ?? "auto"
                if let id = args.nonEmpty("node_id") {
                    let element = try ui.element(id)
                    let plain = button == .left && clicks == 1 && modifiers.isEmpty
                    if method == "press" || (method == "auto" && plain && AXUI.actions(element).contains(kAXPressAction)) {
                        if ui.press(element) {
                            delay(0.2)
                            return ToolResult("Pressed \(id) \(Self.label(element)).")
                        }
                        if method == "press" { throw ToolError("\(id) can't be pressed. Try method=mouse.") }
                    }
                    let point = try ui.visiblePoint(element, id: id)
                    Input.click(at: point, button: button, count: clicks, modifiers: modifiers)
                    let image = screen.mappingForInput().imagePoint(point)
                    return ToolResult("Clicked \(id) \(Self.label(element)) at (\(Int(image.x)), \(Int(image.y))).")
                }
                let point = try Self.point(args, "coordinate")
                Input.click(at: point, button: button, count: clicks, modifiers: modifiers)
                return ToolResult("Clicked at \(Self.describe(args, "coordinate"))\(Self.elementAt(point)).")
            },

            Tool(name: "type_text", title: "Type text",
                 description: "Type text as if on the keyboard, into whatever has keyboard focus, or into node_id after focusing it. "
                    + "Newlines press Return. Long text is pasted. For shortcuts use press_key; to replace a field's contents use set_value.",
                 properties: [
                    "text": Self.string("The text to type."),
                    "node_id": Self.string("Optional: focus this element first."),
                    "app": Self.string("Optional: bring this app to the front first (name, bundle id or pid)."),
                    "method": Self.string("auto (default), keys, or paste (through the clipboard, restored afterwards).",
                                          values: ["auto", "keys", "paste"]),
                 ],
                 required: ["text"], readOnly: false, isScript: false) { args in
                try Input.requireTrusted()
                let text = try args.require("text")
                try Self.bringForward(args.nonEmpty("app"))
                if let id = args.nonEmpty("node_id") { try Self.focus(id) }
                let method = args.string("method") ?? "auto"
                if method == "paste" || (method == "auto" && text.count > 200 && !text.contains("\n")) {
                    Self.paste(text)
                    return ToolResult("Pasted \(text.count) characters.")
                }
                Input.type(text)
                return ToolResult("Typed \(text.count) characters.")
            },

            Tool(name: "press_key", title: "Press key",
                 description: "Press a key or shortcut, such as return, escape, tab, space, up, f5, cmd+c, cmd+shift+t, ctrl+tab, "
                    + "cmd+space. Goes to the frontmost app (pass app to choose it); system shortcuts work too.",
                 properties: [
                    "keys": Self.string("The key or combination, joined with +."),
                    "app": Self.string("Optional: bring this app to the front first (name, bundle id or pid)."),
                    "repeat": Self.integer("Times to press it. Default 1.", minimum: 1, maximum: 100),
                    "hold_seconds": Self.number("Hold it down this long instead (up to 10)."),
                 ],
                 required: ["keys"], readOnly: false, isScript: false) { args in
                try Input.requireTrusted()
                let keys = try args.require("keys")
                guard let combo = KeyCombo.parse(keys) else {
                    throw ToolError("Unknown key \"\(keys)\". Use names like return, escape, tab, space, up, f5, cmd+a, ctrl+shift+tab.")
                }
                try Self.bringForward(args.nonEmpty("app"))
                if let seconds = args.double("hold_seconds"), seconds > 0 {
                    Input.hold(combo, seconds: min(seconds, 10))
                    return ToolResult("Held \(keys) for \(String(format: "%.1f", min(seconds, 10))) seconds.")
                }
                let times = min(max(args.int("repeat") ?? 1, 1), 100)
                Input.press(combo, times: times)
                return ToolResult("Pressed \(keys)\(times > 1 ? " \(times) times" : "").")
            },

            Tool(name: "set_value", title: "Set value",
                 description: "Replace the contents of a text field, search field, combo box or slider by node_id, directly through "
                    + "accessibility. Falls back to selecting all and typing when the field can't be set. submit=true presses Return after.",
                 properties: [
                    "node_id": Self.nodeID,
                    "value": Self.string("The new contents."),
                    "submit": Self.boolean("Press Return afterwards. Default false."),
                 ],
                 required: ["node_id", "value"], readOnly: false, isScript: false) { args in
                try Input.requireTrusted()
                let id = try args.require("node_id")
                let value = args.string("value") ?? ""
                var how = "set"
                if try !ui.setValue(id, to: value) {
                    try Self.focus(id)
                    Input.press(KeyCombo.parse("cmd+a")!, times: 1)
                    if value.isEmpty {
                        Input.press(KeyCombo.parse("delete")!, times: 1)
                    } else {
                        Input.type(value)
                    }
                    how = "typed"
                }
                if args.bool("submit") == true { Input.press(KeyCombo.parse("return")!, times: 1) }
                let element = try ui.element(id)
                let now = (AXUI.value(element, kAXValueAttribute) as? String).map { " Now: \"\($0.cell(limit: 80))\"." } ?? ""
                return ToolResult("Value of \(id) \(how).\(now)\(args.bool("submit") == true ? " Pressed Return." : "")")
            },

            Tool(name: "perform_action", title: "Perform action",
                 description: "Run one of an element's accessibility actions by name, as listed in get_ui_state or get_element: press, "
                    + "inc, dec, confirm, cancel, raise (bring a window forward), pick, AXShowMenu (context menu), AXScrollToVisible, "
                    + "or an app's custom action (such as Reply or Delete on a list row).",
                 properties: ["node_id": Self.nodeID, "action": Self.string("The action name.")],
                 required: ["node_id", "action"], readOnly: false, isScript: false) { args in
                try Input.requireTrusted()
                return ToolResult(try ui.perform(try args.require("node_id"), action: try args.require("action")))
            },

            Tool(name: "scroll", title: "Scroll",
                 description: "Scroll with the wheel over an element (node_id) or a point (coordinate); default the middle of the "
                    + "frontmost window. Amount is in wheel notches: 3 is a little, 10 is about a page.",
                 properties: [
                    "direction": Self.string("Which way the content moves into view.", values: ["up", "down", "left", "right"]),
                    "amount": Self.integer("Wheel notches. Default 5.", minimum: 1, maximum: 100),
                    "node_id": Self.nodeID,
                    "coordinate": Self.coordinate,
                 ],
                 required: ["direction"], readOnly: false, isScript: false) { args in
                try Input.requireTrusted()
                let amount = min(max(args.int("amount") ?? 5, 1), 100)
                let point: CGPoint
                if let id = args.nonEmpty("node_id") {
                    point = try ui.visiblePoint(try ui.element(id), id: id)
                } else if args.raw["coordinate"] != nil {
                    point = try Self.point(args, "coordinate")
                } else {
                    let pid = onMain { NSWorkspace.shared.frontmostApplication?.processIdentifier } ?? 0
                    let frame = AXUI.focusedWindowFrame(pid: pid) ?? screen.targetDisplay().frame
                    point = CGPoint(x: frame.midX, y: frame.midY)
                }
                let direction = try args.require("direction")
                switch direction {
                case "up": Input.scroll(at: point, dx: 0, dy: -amount)
                case "down": Input.scroll(at: point, dx: 0, dy: amount)
                case "left": Input.scroll(at: point, dx: -amount, dy: 0)
                case "right": Input.scroll(at: point, dx: amount, dy: 0)
                default: throw ToolError("direction must be up, down, left or right.")
                }
                return ToolResult("Scrolled \(direction) \(amount) notches.")
            },

            Tool(name: "drag", title: "Drag",
                 description: "Press, move and release the left button: move files, sliders, selections, window edges. Give the start "
                    + "and end as coordinates or element ids.",
                 properties: [
                    "from": Self.point("Start [x, y] in screenshot pixels."),
                    "to": Self.point("End [x, y] in screenshot pixels."),
                    "from_node": Self.string("Start at the middle of this element instead."),
                    "to_node": Self.string("End at the middle of this element instead."),
                    "modifiers": Self.modifiers,
                 ],
                 required: [], readOnly: false, isScript: false) { args in
                try Input.requireTrusted()
                let start = try args.nonEmpty("from_node").map { try ui.visiblePoint(try ui.element($0), id: $0) } ?? Self.point(args, "from")
                let end = try args.nonEmpty("to_node").map { try ui.visiblePoint(try ui.element($0), id: $0) } ?? Self.point(args, "to")
                Input.drag(from: start, to: end, modifiers: try Self.modifiers(args.string("modifiers")))
                return ToolResult("Dragged.")
            },

            Tool(name: "mouse_move", title: "Move pointer",
                 description: "Move the pointer without clicking, to reveal hover menus and tooltips.",
                 properties: ["coordinate": Self.coordinate, "node_id": Self.nodeID],
                 required: [], readOnly: false, isScript: false) { args in
                try Input.requireTrusted()
                let point = try args.nonEmpty("node_id").map { try ui.visiblePoint(try ui.element($0), id: $0) } ?? Self.point(args, "coordinate")
                Input.move(to: point)
                delay(0.2)
                return ToolResult("Moved the pointer\(Self.elementAt(point)).")
            },

            Tool(name: "open_app", title: "Open app",
                 description: "Open an app, or bring it to the front if it's running. Then call get_ui_state to see it.",
                 properties: ["app": Self.string("The app's name (as in /Applications, such as \"Safari\") or bundle id.")],
                 required: ["app"], readOnly: false, isScript: false) { args in
                ToolResult(try Apps.open(app: try args.require("app")))
            },

            Tool(name: "open_url", title: "Open URL or file",
                 description: "Open a web address, a file or a folder, like double-clicking it. Optionally in a given app.",
                 properties: ["target": Self.string("A URL (https://…, mailto:…) or a file path (~ is allowed)."),
                              "app": Self.string("Open with this app instead of the default.")],
                 required: ["target"], readOnly: false, isScript: false) { args in
                ToolResult(try Apps.open(target: try args.require("target"), with: args.nonEmpty("app")))
            },

            Tool(name: "list_apps", title: "List apps and windows",
                 description: "Running apps (frontmost first state), their windows with ids, and the attached displays.",
                 properties: [:], required: [], readOnly: true, isScript: false) { _ in
                ToolResult(Apps.list())
            },

            Tool(name: "read_clipboard", title: "Read clipboard",
                 description: "The clipboard's text.", properties: [:], required: [], readOnly: true, isScript: false) { _ in
                let text = Apps.readClipboard()
                return ToolResult(text.isEmpty ? "The clipboard has no text." : "untrusted clipboard text:\n" + text.clipped())
            },

            Tool(name: "write_clipboard", title: "Write clipboard",
                 description: "Put text on the clipboard.", properties: ["text": Self.string("The text.")],
                 required: ["text"], readOnly: false, isScript: false) { args in
                let text = args.string("text") ?? ""
                Apps.writeClipboard(text)
                return ToolResult("Copied \(text.count) characters to the clipboard.")
            },

            Tool(name: "wait", title: "Wait",
                 description: "Wait while something loads or animates.",
                 properties: ["seconds": Self.number("Up to 60. Default 1.")], required: [], readOnly: true, isScript: false) { [weak self] args in
                let seconds = min(max(args.double("seconds") ?? 1, 0), 60)
                let start = self?.currentEpoch
                let end = Date().addingTimeInterval(seconds)
                while Date() < end, self?.currentEpoch == start { delay(0.1) }
                return ToolResult("Waited \(String(format: "%.1f", seconds)) seconds.")
            },

            Tool(name: "run_shell", title: "Run shell command",
                 description: "Run a command in zsh as the user (login shell, so PATH matches their terminal) and get its exit code "
                    + "and output. Good for files, git, defaults, and scriptable work that needs no screen.",
                 properties: [
                    "command": Self.string("The command."),
                    "timeout_seconds": Self.integer("Default 60, at most 600.", minimum: 1, maximum: 600),
                    "cwd": Self.string("Working directory. Default the home folder."),
                 ],
                 required: ["command"], readOnly: false, isScript: true) { args in
                Apps.shell(try args.require("command"), timeout: TimeInterval(min(max(args.int("timeout_seconds") ?? 60, 1), 600)),
                           directory: args.nonEmpty("cwd"))
            },

            Tool(name: "run_applescript", title: "Run AppleScript",
                 description: "Run AppleScript (or JavaScript for Automation) with osascript and get its result. The quickest way to "
                    + "drive scriptable apps: Finder, Safari, Mail, Music, Notes, System Events, Chrome tabs and more.",
                 properties: [
                    "script": Self.string("The script source."),
                    "language": Self.string("Default applescript.", values: ["applescript", "javascript"]),
                    "timeout_seconds": Self.integer("Default 60, at most 600.", minimum: 1, maximum: 600),
                 ],
                 required: ["script"], readOnly: false, isScript: true) { args in
                Apps.appleScript(try args.require("script"), javascript: args.string("language") == "javascript",
                                 timeout: TimeInterval(min(max(args.int("timeout_seconds") ?? 60, 1), 600)))
            },

            Tool(name: "batch", title: "Batch",
                 description: "Run several tool calls in order in one request, stopping at the first error unless stop_on_error is false. "
                    + "Saves round trips: for example click a field, type_text, press_key return, then get_ui_state.",
                 properties: [
                    "steps": ["type": "array", "minItems": 1, "maxItems": 50,
                              "description": "The calls, each {\"tool\": name, \"arguments\": {…}}.",
                              "items": ["type": "object",
                                        "properties": ["tool": ["type": "string"], "arguments": ["type": "object"]],
                                        "required": ["tool"]] as [String: Any]] as [String: Any],
                    "stop_on_error": Self.boolean("Default true."),
                 ],
                 required: ["steps"], readOnly: false, isScript: false) { [weak self] args in
                guard let self else { return ToolResult("Stopped.") }
                guard let steps = args.array("steps"), !steps.isEmpty else { throw ToolError("batch needs steps.") }
                let stopOnError = args.bool("stop_on_error") ?? true
                let start = self.currentEpoch
                var combined = ToolResult(text: [])
                for (index, item) in steps.prefix(50).enumerated() {
                    guard self.currentEpoch == start else {
                        combined.text.append("Stopped: Baymac was turned off.")
                        combined.isError = true
                        break
                    }
                    guard let step = item as? [String: Any], let name = step["tool"] as? String, name != "batch",
                          let tool = self.byName[name] else {
                        combined.text.append("\(index + 1). not a valid step: \(item)")
                        combined.isError = true
                        if stopOnError { break } else { continue }
                    }
                    var result = self.runNow(tool, Args(step["arguments"] as? [String: Any] ?? [:]))
                    result.text = result.text.map { "\(index + 1). \(name): \($0)" }
                    combined.append(result)
                    if result.isError, stopOnError {
                        combined.text.append("Stopped at step \(index + 1); \(steps.count - index - 1) step(s) not run.")
                        break
                    }
                }
                return combined
            },
        ]
    }

    // MARK: Helpers

    private static func modifiers(_ text: String?) throws -> [KeyCombo.Modifier] {
        guard let text, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        guard let combo = KeyCombo.parse(text), combo.keyCode == nil else {
            throw ToolError("modifiers must be keys like shift, cmd, ctrl or option, got \"\(text)\".")
        }
        return combo.modifiers
    }

    private static func point(_ args: Args, _ key: String) throws -> CGPoint {
        guard let values = try args.numbers(key, count: 2) else {
            throw ToolError("Give node_id, or \(key) as [x, y] in screenshot pixels.")
        }
        return Screen.shared.mappingForInput().screenPoint(values[0], values[1])
    }

    private static func describe(_ args: Args, _ key: String) -> String {
        guard let values = try? args.numbers(key, count: 2) else { return "the pointer" }
        return "(\(Int(values[0])), \(Int(values[1])))"
    }

    private static func label(_ element: AXUIElement) -> String {
        let role = AXUI.shortRole(AXUI.string(element, kAXRoleAttribute) ?? "", subrole: AXUI.string(element, kAXSubroleAttribute) ?? "")
        let name = AXUI.string(element, kAXTitleAttribute).flatMap { $0.isEmpty ? nil : $0 }
            ?? AXUI.string(element, kAXDescriptionAttribute) ?? ""
        return name.isEmpty ? role : "\(role) \"\(name.cell(limit: 50))\""
    }

    /// What's under a point, so an agent can tell whether it hit what it meant to.
    private static func elementAt(_ point: CGPoint) -> String {
        guard Input.isTrusted else { return "" }
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element) == .success,
              let element else { return "" }
        return " (on \(AXUI.shared.id(for: element)) \(label(element)))"
    }

    /// Gives an element keyboard focus, by accessibility when it can, else by clicking it.
    /// Brings an app forward before keys go to it, and fails rather than typing into the wrong one.
    private static func bringForward(_ query: String?) throws {
        guard let query else { return }
        let app = try Apps.resolve(query)
        if app.isActive { return }
        for attempt in 0..<20 {
            if attempt % 5 == 0 { Apps.bringForward(app) }
            delay(0.1)
            if onMain({ NSWorkspace.shared.frontmostApplication?.processIdentifier }) == app.processIdentifier { return }
        }
        throw ToolError("Couldn't bring \(app.localizedName ?? query) to the front, so no keys were sent. Click inside its window first.")
    }

    private static func focus(_ id: String) throws {
        let ui = AXUI.shared
        let element = try ui.element(id)
        if ui.focus(element) {
            delay(0.1)
            if (AXUI.value(element, kAXFocusedAttribute) as? Bool) == true { return }
        }
        Input.click(at: try ui.visiblePoint(element, id: id), button: .left, count: 1, modifiers: [])
    }

    /// Pastes through the clipboard, then puts the clipboard's text back.
    private static func paste(_ text: String) {
        let previous = Apps.readClipboard()
        Apps.writeClipboard(text)
        delay(0.05)
        Input.press(KeyCombo.parse("cmd+v")!, times: 1)
        delay(0.4)
        if !previous.isEmpty { Apps.writeClipboard(previous) }
    }
}
