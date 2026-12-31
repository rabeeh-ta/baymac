import AppKit
import AVFoundation

/// Every tool Baymac offers, their JSON schemas, and where they run. Tools that touch the screen run
/// one at a time on one queue; scripts and audio run beside them. A call that has to wait its turn (the person
/// is using the Mac, or another agent has the app) waits outside that queue, so others keep going meanwhile.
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
        /// Runs beside the screen tools, as audio does.
        var aside = false
        /// Says what changed afterwards, as its `then` argument asks.
        var reports = false
        let run: (Args) throws -> ToolResult
    }

    private var tools: [Tool] = []
    private var byName: [String: Tool] = [:]
    private let controlQueue = DispatchQueue(label: "baymac.control", qos: .userInitiated)
    private let scriptQueue = DispatchQueue(label: "baymac.scripts", qos: .userInitiated, attributes: .concurrent)
    private let asideQueue = DispatchQueue(label: "baymac.aside", qos: .userInitiated, attributes: .concurrent)
    private let waitingQueue = DispatchQueue(label: "baymac.waiting", qos: .userInitiated, attributes: .concurrent)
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

    /// Stops a running batch before its next step, calls waiting for a turn, and any talking, for when the
    /// server turns off.
    func cancelRunning() {
        epochLock.lock()
        epoch += 1
        epochLock.unlock()
        Voice.shared.stop()
        Turns.shared.releaseAll()
    }

    private var currentEpoch: Int {
        epochLock.lock()
        defer { epochLock.unlock() }
        return epoch
    }

    func call(_ name: String, arguments: [String: Any], caller: Caller, completion: @escaping (ToolResult) -> Void) {
        guard let tool = byName[name] else { return completion(ToolResult(text: ["Unknown tool \(name)."], isError: true)) }
        let args = Args(arguments)
        let queue = tool.isScript ? scriptQueue : tool.aside ? asideQueue : waitingQueue
        queue.async {
            completion(Caller.acting(as: caller) { self.perform(tool, args, epoch: self.currentEpoch, inBatch: false) })
        }
    }

    /// Runs a tool and returns its result, waiting outside the control queue for its turn and for the app to settle.
    private func perform(_ tool: Tool, _ args: Args, epoch: Int, inBatch: Bool) -> ToolResult {
        if tool.isScript || tool.aside { return runNow(tool, args) }
        let caller = Caller.current
        var then = Settle.Then.nothing
        if tool.reports {
            guard let asked = Settle.Then(rawValue: args.nonEmpty("then") ?? (inBatch ? "nothing" : "changes")) else {
                return ToolResult(text: ["then must be changes, screenshot or nothing. Nothing was done."], isError: true)
            }
            then = asked
        }
        let start = Date()
        var before: Settle.Look?
        var lookedAt = Date.distantPast
        while true {
            // Looked at again after a long wait for a turn, so another agent's changes don't count as this call's.
            if then != .nothing, Date().timeIntervalSince(lookedAt) > 2 {
                before = Self.settleTarget(args).flatMap(Settle.look)
                lookedAt = Date()
            }
            let outcome = controlQueue.sync { Caller.acting(as: caller) { self.attempt(tool, args) } }
            switch outcome {
            case var .done(result):
                if then != .nothing, !result.isError {
                    result.append(Settle.report(since: before, screenshot: then == .screenshot) { self.currentEpoch != epoch })
                    Turns.shared.touch(caller)
                }
                return result
            case let .blocked(blocked):
                let waited = Date().timeIntervalSince(start)
                guard waited < Turns.patience, currentEpoch == epoch else {
                    return ToolResult(text: [Self.gaveUp(blocked, waited: waited)], isError: true)
                }
                delay(0.25)
            }
        }
    }

    /// The app and window an action is about to change, to look at before and after it.
    private static func settleTarget(_ args: Args) -> Settle.Target? {
        guard Input.isTrusted else { return nil }
        if let id = args.nonEmpty("node_id") {
            guard let element = try? AXUI.shared.element(id), let pid = AXUI.pid(of: element) else { return nil }
            return Settle.Target(pid: pid, window: (Windows.window(of: element) ?? Windows.main(of: pid))?.id)
        }
        if args.nonEmpty("window") != nil || args.nonEmpty("app") != nil {
            guard let (app, window) = try? target(args) else { return nil }
            // By name without a window, the control can be in any of the app's windows.
            let anywhere = window == nil && args.nonEmpty("name") != nil
            return Settle.Target(pid: app.processIdentifier,
                                 window: anywhere ? nil : (window?.ref ?? Windows.main(of: app.processIdentifier))?.id)
        }
        if args.raw["coordinate"] != nil, let point = try? point(args, "coordinate"),
           let window = Screen.shared.mappingForInput().window ?? Windows.topmost(at: point) {
            return Settle.Target(pid: window.pid, window: window.id)
        }
        guard let pid = BackgroundInput.frontmostPID() else { return nil }
        return Settle.Target(pid: pid, window: args.nonEmpty("name") != nil ? nil : Windows.main(of: pid)?.id)
    }

    /// The app a call means and, when it names one, the window.
    private static func target(_ args: Args) throws -> (NSRunningApplication, ChosenWindow?) {
        guard let id = args.nonEmpty("window") else { return (try Apps.resolve(args.nonEmpty("app")), nil) }
        let window = try Windows.chosen(id)
        guard let app = NSRunningApplication(processIdentifier: window.ref.pid) else { throw ToolError("Window \(id)'s app has quit.") }
        if let query = args.nonEmpty("app"), try Apps.resolve(query).processIdentifier != window.ref.pid {
            throw ToolError("Window \(id) belongs to \(window.ref.appName), not \(query).")
        }
        return (app, window)
    }

    private enum Outcome {
        case done(ToolResult)
        case blocked(TurnBlocked)
    }

    /// Runs a tool once. A call that isn't its turn yet has done nothing, and comes back blocked.
    private func attempt(_ tool: Tool, _ args: Args) -> Outcome {
        do {
            let result = try runChecked(tool, args)
            Turns.shared.touch(Caller.current)
            return .done(result)
        } catch let blocked as TurnBlocked {
            return .blocked(blocked)
        } catch let error as ToolError {
            return .done(ToolResult(text: [error.message], isError: true))
        } catch {
            return .done(ToolResult(text: ["\(error)"], isError: true))
        }
    }

    private func runNow(_ tool: Tool, _ args: Args) -> ToolResult {
        do {
            return try runChecked(tool, args)
        } catch let blocked as TurnBlocked {
            return ToolResult(text: [Self.gaveUp(blocked, waited: 0)], isError: true)
        } catch let error as ToolError {
            return ToolResult(text: [error.message], isError: true)
        } catch {
            return ToolResult(text: ["\(error)"], isError: true)
        }
    }

    private func runChecked(_ tool: Tool, _ args: Args) throws -> ToolResult {
        if tool.isScript, !Settings.shared.allowScripts {
            return ToolResult(text: ["\(tool.name) is turned off in Baymac's settings."], isError: true)
        }
        return try tool.run(args)
    }

    private static func gaveUp(_ blocked: TurnBlocked, waited: TimeInterval) -> String {
        let wait = waited >= 1 ? " Baymac waited \(Int(waited.rounded())) seconds for a turn." : ""
        switch blocked.reason {
        case .person:
            return blocked.message + wait + " Nothing was done. Try again in a moment. Meanwhile you can work in another "
                + "app in the background: pass app to get_ui_state, click, type_text and press_key, and Baymac acts on that "
                + "app without the person's pointer and keyboard."
        case .agent:
            return blocked.message + wait + " Nothing was done. Try again in a moment (call wait first), or work in a "
                + "different app."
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
    private static let delivery = string("auto (default): straight to the app's window when Baymac can, so the person keeps their "
        + "pointer, keyboard and app; else the shared pointer and keyboard. background: only that way, or fail. foreground: "
        + "the shared pointer and keyboard, waiting until the person pauses.", values: ["auto", "background", "foreground"])
    private static let coordinate = point("[x, y] in pixels of the latest screenshot (the same pixels as get_ui_state bounds).")
    private static let windowArgument = string("A window id from list_apps, such as e40, when the app has several. Fails if it's closed.")
    private static let then = string("What to return once the app settles. changes (default; in a batch, nothing): what appeared, "
        + "went away or changed. screenshot: that and a picture of the window. nothing: return at once.",
        values: ["changes", "screenshot", "nothing"])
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
                    + "perform_action by id. Set include_screenshot=true to also see it, with element ids drawn on it; use that for "
                    + "images, canvases and custom-drawn apps the tree doesn't describe. With app, the screenshot and the bounds are of "
                    + "that app's window alone, as it looks even behind other windows, so you can work there while the person works "
                    + "in front.",
                 properties: [
                    "app": Self.string("App name, bundle id or pid. Default: the frontmost app, measured on its display. Naming an app "
                        + "measures in its window instead."),
                    "window": Self.windowArgument,
                    "include_screenshot": Self.boolean("Also return a screenshot (of the app's window when app is given). Default false."),
                    "annotate": Self.boolean("With include_screenshot: draw element boxes and ids on it. Default true."),
                    "include_menu_bar": Self.boolean("List every menu and menu item of the app's menu bar. Default false (top-level menus only)."),
                    "include_offscreen": Self.boolean("Include elements scrolled out of view. Default false."),
                    "max_nodes": Self.integer("Most elements to list. Default 400.", minimum: 20, maximum: 5000),
                 ],
                 required: [], readOnly: true, isScript: false) { args in
                let (app, window) = try Self.target(args)
                var options = AXUI.Options()
                options.includeMenuBar = args.bool("include_menu_bar") ?? false
                options.includeOffscreen = args.bool("include_offscreen") ?? false
                options.maxNodes = min(max(args.int("max_nodes") ?? 400, 20), 5000)
                options.scopeToWindow = Self.scoped(args)
                let snapshot = try ui.snapshot(app: app, options: options, window: window)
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
                    "window": Self.windowArgument,
                    "max_results": Self.integer("Default 30.", minimum: 1, maximum: 500),
                 ],
                 required: ["query"], readOnly: true, isScript: false) { args in
                let (app, window) = try Self.target(args)
                let limit = min(max(args.int("max_results") ?? 30, 1), 500)
                let snapshot = try ui.find(app: app, query: args.string("query") ?? "", role: args.nonEmpty("role"), limit: limit,
                                           scoped: Self.scoped(args), window: window)
                return ToolResult(ui.render(snapshot, indent: false, withContext: true))
            },

            Tool(name: "get_element", title: "Get element details",
                 description: "Every accessibility attribute of one element, with full untruncated values (long text, URLs, "
                    + "selected text), its parent and children ids, and its actions with descriptions.",
                 properties: ["node_id": Self.nodeID], required: ["node_id"], readOnly: true, isScript: false) { args in
                ToolResult(try ui.describe(try args.require("node_id")))
            },

            Tool(name: "screenshot", title: "Screenshot",
                 description: "Take a screenshot of the current display (the one with the frontmost window), or with app, of that "
                    + "app's window alone, even while it's behind other windows. Coordinates you send to click, scroll and drag are "
                    + "pixels of your latest screenshot. Pass display to look at another monitor.",
                 properties: [
                    "display": Self.string("A display name from list_apps, or \"auto\" to follow the frontmost window again."),
                    "app": Self.string("Show this app's main window alone (name, bundle id or pid), in front or not."),
                    "window": Self.string("Show this window alone, by its id from list_apps."),
                    "save_to": Self.string("Save the full-size picture to this .png or .jpg path on the Mac, and return the path "
                        + "instead of the picture. Coordinates keep referring to the last screenshot you saw."),
                    "overwrite": Self.boolean("With save_to: replace an existing file. Default false."),
                 ],
                 required: [], readOnly: true, isScript: false) { args in
                var chosen: WindowRef?
                if args.nonEmpty("app") != nil || args.nonEmpty("window") != nil {
                    let (app, picked) = try Self.target(args)
                    guard let window = picked?.ref ?? Windows.main(of: app.processIdentifier) else {
                        throw ToolError("\(app.localizedName ?? "The app") has no window open to show.")
                    }
                    chosen = window
                }
                if let path = args.nonEmpty("save_to") {
                    guard Settings.shared.allowScripts else {
                        throw ToolError("Saving files is off while scripts are turned off in Baymac's settings.")
                    }
                    let display = try args.nonEmpty("display").flatMap { $0.lowercased() == "auto" ? nil : try Self.display($0) }
                    let (size, saved) = try screen.save(window: chosen, display: display ?? screen.targetDisplay(), to: path,
                                                        overwrite: args.bool("overwrite") ?? false)
                    return ToolResult("Saved a \(Int(size.width))x\(Int(size.height)) picture to \(saved).")
                }
                if let window = chosen {
                    let mapping = screen.windowMapping(window)
                    let image = try screen.screenshot(mapping)
                    var text = "Screenshot of the \(mapping.description)."
                    if let top = Windows.topmost(at: CGPoint(x: window.frame.midX, y: window.frame.midY)), top.pid != window.pid {
                        text += " On screen it's behind \(top.appName), so the person doesn't see it; Baymac can still work in it."
                    }
                    return ToolResult(text: [text], images: [image])
                }
                if let name = args.nonEmpty("display") {
                    if name.lowercased() == "auto" {
                        screen.pin(nil)
                    } else {
                        screen.pin(try Self.display(name))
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
                let (image, size) = try screen.zoom(rect: rect, in: mapping)
                return ToolResult(text: ["Zoomed view (\(Int(size.width))x\(Int(size.height))). Click coordinates still refer to the full screenshot."],
                                  images: [image])
            },

            Tool(name: "click", title: "Click",
                 description: "Click a control by name or node_id, or a point by coordinate. By name saves looking first: it clicks the one "
                    + "enabled control that fits, and if several do it lists them and clicks nothing. With an element and a plain left click, Baymac presses "
                    + "the control through accessibility. Otherwise it clicks straight into the app's window (delivery auto): the "
                    + "person's pointer doesn't move and their app stays in front, even when the window is behind others. It uses the "
                    + "shared pointer only where that can't work (the menu bar, the Dock) or with delivery=foreground. Use clicks=2 to "
                    + "double-click, button=right for a context menu.",
                 properties: [
                    "name": Self.string("The control's name, such as Save. An exact name beats a partial one."),
                    "role": Self.string("With name: only this role, such as button or link."),
                    "app": Self.string("With name: the app to look in. Default: the frontmost app."),
                    "window": Self.string("With name: look only in this window, by its id from list_apps."),
                    "node_id": Self.nodeID,
                    "coordinate": Self.coordinate,
                    "button": Self.string("Default left.", values: ["left", "right", "middle"]),
                    "clicks": Self.integer("1, 2 or 3. Default 1.", minimum: 1, maximum: 3),
                    "modifiers": Self.modifiers,
                    "method": Self.string("auto (default): accessibility press when possible. mouse: always a click.",
                                          values: ["auto", "press", "mouse"]),
                    "delivery": Self.delivery,
                    "then": Self.then,
                 ],
                 required: [], readOnly: false, isScript: false, reports: true) { args in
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
                var nodeID = args.nonEmpty("node_id")
                if nodeID == nil, let name = args.nonEmpty("name") {
                    guard args.raw["coordinate"] == nil else { throw ToolError("Give name or coordinate, not both.") }
                    let (app, window) = try Self.target(args)
                    nodeID = try ui.control(named: name, role: args.nonEmpty("role"), pid: app.processIdentifier, window: window)
                }
                if let id = nodeID {
                    let element = try ui.element(id)
                    let pid = AXUI.pid(of: element)
                    // Read before acting: the element may be gone afterwards.
                    let label = Self.label(element)
                    let plain = button == .left && clicks == 1 && modifiers.isEmpty
                    if method == "press" || (method == "auto" && plain && AXUI.actions(element).contains(kAXPressAction)) {
                        if let pid { try Self.claimApp(pid) }
                        if BackgroundInput.guarded(target: pid ?? 0, { ui.press(element) }) {
                            delay(0.2)
                            return ToolResult("Pressed \(id) \(label).")
                        }
                        if method == "press" { throw ToolError("\(id) can't be pressed. Try method=mouse.") }
                    }
                    // A context menu without the pointer, where the element offers one.
                    if button == .right, clicks == 1, modifiers.isEmpty, method == "auto", args.string("delivery") != "foreground",
                       AXUI.actions(element).contains("AXShowMenu") {
                        if let pid { try Self.claimApp(pid) }
                        if BackgroundInput.guarded(target: pid ?? 0, { AXUIElementPerformAction(element, "AXShowMenu" as CFString) == .success }) {
                            delay(0.3)
                            return ToolResult("Opened the context menu of \(id) \(label); get_ui_state shows its items.")
                        }
                    }
                    let point = try ui.visiblePoint(element, id: id)
                    let route = try Self.route(args, at: point, element: element)
                    try Self.claim(route, app: pid)
                    let how = try Self.click(route, at: point, element: element, button: button, count: clicks, modifiers: modifiers)
                    let image = screen.mappingForInput().imagePoint(point)
                    return ToolResult("Clicked \(id) \(label) at (\(Int(image.x)), \(Int(image.y)))\(how).")
                }
                let point = try Self.point(args, "coordinate")
                let route = try Self.route(args, at: point, element: nil)
                try Self.claim(route, app: nil)
                // In the background, read it before the click changes what's there; the shared pointer may have to
                // uncover the spot first.
                var hit = ""
                if case .background = route { hit = Self.elementAt(point, route: route) }
                let how = try Self.click(route, at: point, element: nil, button: button, count: clicks, modifiers: modifiers)
                if case .foreground = route { hit = Self.elementAt(point, route: route) }
                return ToolResult("Clicked at \(Self.describe(args, "coordinate"))\(how)\(hit).")
            },

            Tool(name: "type_text", title: "Type text",
                 description: "Type text. With app or node_id, Baymac types straight into that app in the background (delivery auto): "
                    + "into node_id, or else into whatever has focus inside that app, while the person keeps their own keyboard and "
                    + "app. Without either, it types into the frontmost app with the shared keyboard. Newlines press Return. Long "
                    + "text is pasted. For shortcuts use press_key; to replace a field's contents use set_value.",
                 properties: [
                    "text": Self.string("The text to type."),
                    "node_id": Self.string("Optional: type into this element."),
                    "app": Self.string("Optional: the app to type into (name, bundle id or pid). Without it, keys go to the frontmost app."),
                    "method": Self.string("auto (default), keys, or paste (through the clipboard, restored afterwards).",
                                          values: ["auto", "keys", "paste"]),
                    "delivery": Self.delivery,
                 ],
                 required: ["text"], readOnly: false, isScript: false) { args in
                try Input.requireTrusted()
                let text = try args.require("text")
                let method = args.string("method") ?? "auto"
                let nodeID = args.nonEmpty("node_id")
                let element = try nodeID.map { try ui.element($0) }
                let appQuery = args.nonEmpty("app")
                let pid = try element.flatMap { AXUI.pid(of: $0) } ?? appQuery.map { try Apps.resolve($0).processIdentifier }
                let usePaste = method == "paste" || (method == "auto" && text.count > 200 && !text.contains("\n"))
                if Self.inBackground(args, hasTarget: pid != nil) {
                    guard let pid else { throw ToolError("delivery=background needs app or node_id, to know which app to type into.") }
                    try Self.claimApp(pid)
                    let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "the app"
                    return try BackgroundInput.guarded(target: pid) {
                        if let element, let nodeID {
                            if method != "keys", !usePaste, BackgroundInput.insert(text, into: element) {
                                return ToolResult("Typed \(text.count) characters into \(nodeID) through accessibility, in the background.")
                            }
                            _ = ui.focus(element)
                        }
                        let window = element.flatMap(Windows.window(of:)) ?? Windows.main(of: pid)
                        let into = element == nil ? "the focused element of \(name)" : "\(nodeID ?? "it") in \(name)"
                        let note = AppKind.isChromium(pid)
                            ? " \(name) is built on Chromium, which can ignore typing in the background: check with get_ui_state, and "
                              + "if nothing arrived, set_value or delivery=foreground will do it."
                            : ""
                        if usePaste {
                            Self.pasteInBackground(text, pid: pid, window: window)
                            return ToolResult("Pasted \(text.count) characters into \(into), in the background.\(note)")
                        }
                        try BackgroundInput.type(text, pid: pid, window: window)
                        return ToolResult("Typed \(text.count) characters into \(into), in the background.\(note)")
                    }
                }
                try Self.claim(.foreground, app: pid)
                try Self.bringForward(appQuery)
                if let nodeID { try Self.focus(nodeID) }
                if usePaste {
                    Self.paste(text)
                    return ToolResult("Pasted \(text.count) characters.")
                }
                try Input.type(text)
                return ToolResult("Typed \(text.count) characters.")
            },

            Tool(name: "press_key", title: "Press key",
                 description: "Press a key or shortcut, such as return, escape, tab, space, up, f5, cmd+c, cmd+shift+t, ctrl+tab. With "
                    + "app, it goes to that app in the background (delivery auto); shortcuts that belong to a menu item, such as cmd+s, "
                    + "choose that item. Without app, it goes to the frontmost app with the shared keyboard; system shortcuts such as "
                    + "cmd+space or cmd+tab work only that way.",
                 properties: [
                    "keys": Self.string("The key or combination, joined with +."),
                    "app": Self.string("Optional: the app to send it to (name, bundle id or pid). Without it, the frontmost app."),
                    "repeat": Self.integer("Times to press it. Default 1.", minimum: 1, maximum: 100),
                    "hold_seconds": Self.number("Hold it down this long instead (up to 10). Uses the shared keyboard."),
                    "delivery": Self.delivery,
                    "then": Self.then,
                 ],
                 required: ["keys"], readOnly: false, isScript: false, reports: true) { args in
                try Input.requireTrusted()
                let keys = try args.require("keys")
                guard let combo = KeyCombo.parse(keys) else {
                    throw ToolError("Unknown key \"\(keys)\". Use names like return, escape, tab, space, up, f5, cmd+a, ctrl+shift+tab.")
                }
                let times = min(max(args.int("repeat") ?? 1, 1), 100)
                let hold = args.double("hold_seconds").flatMap { $0 > 0 ? min($0, 10) : nil }
                let appQuery = args.nonEmpty("app")
                if hold == nil, let appQuery, Self.inBackground(args, hasTarget: true) {
                    let app = try Apps.resolve(appQuery)
                    let pid = app.processIdentifier
                    let name = app.localizedName ?? appQuery
                    try Self.claimApp(pid)
                    let window = Windows.main(of: pid)
                    return BackgroundInput.guarded(target: pid) {
                        // Background keys don't reach an app's menus, so its menu shortcuts go through the menu itself,
                        // once its window believes it has focus (else items that act on the window are disabled).
                        if combo.modifiers.contains(.command), times == 1 {
                            if let window { BackgroundInput.focus(window) }
                            if let title = ui.pressMenuShortcut(combo, pid: pid) {
                                delay(0.2)
                                return ToolResult("Chose \"\(title.cell(limit: 60))\" (\(keys)) from \(name)'s menus, in the background.")
                            }
                        }
                        BackgroundInput.press(combo, times: times, pid: pid, window: window)
                        return ToolResult("Pressed \(keys)\(times > 1 ? " \(times) times" : "") in \(name), in the background.")
                    }
                }
                try Self.claim(.foreground, app: try appQuery.map { try Apps.resolve($0).processIdentifier })
                try Self.bringForward(appQuery)
                if let hold {
                    Input.hold(combo, seconds: hold)
                    return ToolResult("Held \(keys) for \(String(format: "%.1f", hold)) seconds.")
                }
                Input.press(combo, times: times)
                return ToolResult("Pressed \(keys)\(times > 1 ? " \(times) times" : "").")
            },

            Tool(name: "set_value", title: "Set value",
                 description: "Replace the contents of a text field, search field, combo box or slider by node_id, directly through "
                    + "accessibility, whether or not its app is in front. Falls back to selecting all and typing when the field can't "
                    + "be set. submit=true presses Return after.",
                 properties: [
                    "node_id": Self.nodeID,
                    "value": Self.string("The new contents."),
                    "submit": Self.boolean("Press Return afterwards. Default false."),
                    "delivery": Self.delivery,
                    "then": Self.then,
                 ],
                 required: ["node_id", "value"], readOnly: false, isScript: false, reports: true) { args in
                try Input.requireTrusted()
                let id = try args.require("node_id")
                let value = args.string("value") ?? ""
                let element = try ui.element(id)
                let pid = AXUI.pid(of: element)
                let background = pid != nil && Self.inBackground(args, hasTarget: true)
                if let pid { try Self.claimApp(pid) }
                var how = "set"
                try BackgroundInput.guarded(target: pid ?? 0) {
                    if try !ui.setValue(id, to: value) {
                        if background, let pid {
                            _ = ui.focus(element)
                            let window = Windows.window(of: element) ?? Windows.main(of: pid)
                            BackgroundInput.press(KeyCombo.parse("cmd+a")!, times: 1, pid: pid, window: window)
                            if value.isEmpty {
                                BackgroundInput.press(KeyCombo.parse("delete")!, times: 1, pid: pid, window: window)
                            } else {
                                try BackgroundInput.type(value, pid: pid, window: window)
                            }
                        } else {
                            try Self.claim(.foreground, app: pid)
                            try Self.focus(id)
                            Input.press(KeyCombo.parse("cmd+a")!, times: 1)
                            if value.isEmpty {
                                Input.press(KeyCombo.parse("delete")!, times: 1)
                            } else {
                                try Input.type(value)
                            }
                        }
                        how = "typed"
                    }
                    if args.bool("submit") == true {
                        if background, let pid {
                            BackgroundInput.press(KeyCombo.parse("return")!, times: 1, pid: pid, window: Windows.window(of: element))
                        } else {
                            try Self.claim(.foreground, app: pid)
                            Input.press(KeyCombo.parse("return")!, times: 1)
                        }
                    }
                }
                let now = (AXUI.value(element, kAXValueAttribute) as? String).map { " Now: \"\($0.cell(limit: 80))\"." } ?? ""
                return ToolResult("Value of \(id) \(how).\(now)\(args.bool("submit") == true ? " Pressed Return." : "")")
            },

            Tool(name: "perform_action", title: "Perform action",
                 description: "Run one of an element's accessibility actions by name, as listed in get_ui_state or get_element: press, "
                    + "inc, dec, confirm, cancel, raise (bring a window forward), pick, AXShowMenu (context menu), AXScrollToVisible, "
                    + "or an app's custom action (such as Reply or Delete on a list row). Works whether or not the app is in front.",
                 properties: ["node_id": Self.nodeID, "action": Self.string("The action name."), "then": Self.then],
                 required: ["node_id", "action"], readOnly: false, isScript: false, reports: true) { args in
                try Input.requireTrusted()
                let id = try args.require("node_id")
                let pid = AXUI.pid(of: try ui.element(id))
                if let pid { try Self.claimApp(pid) }
                let action = try args.require("action")
                // Raising a window is meant to bring it forward; anything else shouldn't.
                if action.lowercased().contains("raise") { return ToolResult(try ui.perform(id, action: action)) }
                return ToolResult(try BackgroundInput.guarded(target: pid ?? 0) { try ui.perform(id, action: action) })
            },

            Tool(name: "scroll", title: "Scroll",
                 description: "Scroll with the wheel over an element (node_id) or a point (coordinate); default the middle of the window "
                    + "you last looked at. Straight to the app's window by default (delivery auto), without the person's pointer. "
                    + "Amount is in wheel notches: 3 is a little, 10 is about a page.",
                 properties: [
                    "direction": Self.string("Which way the content moves into view.", values: ["up", "down", "left", "right"]),
                    "amount": Self.integer("Wheel notches. Default 5.", minimum: 1, maximum: 100),
                    "node_id": Self.nodeID,
                    "coordinate": Self.coordinate,
                    "delivery": Self.delivery,
                 ],
                 required: ["direction"], readOnly: false, isScript: false) { args in
                try Input.requireTrusted()
                let amount = min(max(args.int("amount") ?? 5, 1), 100)
                let element = try args.nonEmpty("node_id").map { try ui.element($0) }
                let point: CGPoint
                if let element, let id = args.nonEmpty("node_id") {
                    point = try ui.visiblePoint(element, id: id)
                } else if args.raw["coordinate"] != nil {
                    point = try Self.point(args, "coordinate")
                } else if let window = screen.mappingForInput().window {
                    let frame = Windows.info(window.id)?.frame ?? window.frame
                    point = CGPoint(x: frame.midX, y: frame.midY)
                } else {
                    let pid = BackgroundInput.frontmostPID() ?? 0
                    let frame = AXUI.focusedWindowFrame(pid: pid) ?? screen.targetDisplay().frame
                    point = CGPoint(x: frame.midX, y: frame.midY)
                }
                let direction = try args.require("direction")
                let (dx, dy): (Int, Int)
                switch direction {
                case "up": (dx, dy) = (0, -amount)
                case "down": (dx, dy) = (0, amount)
                case "left": (dx, dy) = (-amount, 0)
                case "right": (dx, dy) = (amount, 0)
                default: throw ToolError("direction must be up, down, left or right.")
                }
                let route = try Self.route(args, at: point, element: element)
                try Self.claim(route, app: element.flatMap { AXUI.pid(of: $0) })
                switch route {
                case let .background(window):
                    BackgroundInput.guarded(target: window.pid) { BackgroundInput.scroll(window, at: point, dx: dx, dy: dy) }
                    return ToolResult("Scrolled \(direction) \(amount) notches in \(window.appName), in the background.")
                case .foreground:
                    try Self.uncover(at: point, element: element)
                    Input.scroll(at: point, dx: dx, dy: dy)
                    return ToolResult("Scrolled \(direction) \(amount) notches.")
                }
            },

            Tool(name: "drag", title: "Drag",
                 description: "Press, move and release the left button: move files, sliders, selections, window edges. Give the start "
                    + "and end as coordinates or element ids. Within one app's window it happens in the background (delivery auto); a "
                    + "drag from one app to another uses the shared pointer.",
                 properties: [
                    "from": Self.point("Start [x, y] in screenshot pixels."),
                    "to": Self.point("End [x, y] in screenshot pixels."),
                    "from_node": Self.string("Start at the middle of this element instead."),
                    "to_node": Self.string("End at the middle of this element instead."),
                    "modifiers": Self.modifiers,
                    "delivery": Self.delivery,
                 ],
                 required: [], readOnly: false, isScript: false) { args in
                try Input.requireTrusted()
                let fromElement = try args.nonEmpty("from_node").map { try ui.element($0) }
                let start = try args.nonEmpty("from_node").map { try ui.visiblePoint(try ui.element($0), id: $0) } ?? Self.point(args, "from")
                let end = try args.nonEmpty("to_node").map { try ui.visiblePoint(try ui.element($0), id: $0) } ?? Self.point(args, "to")
                let modifiers = try Self.modifiers(args.string("modifiers"))
                var route = try Self.route(args, at: start, element: fromElement)
                if case let .background(window) = route, !window.frame.contains(end) {
                    if args.string("delivery") == "background" {
                        throw ToolError("That drag leaves \(window.appName)'s window, which only the shared pointer can do. Use delivery=foreground.")
                    }
                    route = .foreground
                }
                try Self.claim(route, app: fromElement.flatMap { AXUI.pid(of: $0) })
                switch route {
                case let .background(window):
                    BackgroundInput.guarded(target: window.pid) { BackgroundInput.drag(window, from: start, to: end, modifiers: modifiers) }
                    return ToolResult("Dragged in \(window.appName), in the background.")
                case .foreground:
                    try Self.uncover(at: start, element: fromElement)
                    Input.drag(from: start, to: end, modifiers: modifiers)
                    return ToolResult("Dragged.")
                }
            },

            Tool(name: "mouse_move", title: "Move pointer",
                 description: "Move the shared pointer without clicking, to reveal hover menus and tooltips. This takes the person's "
                    + "pointer, so it waits until they pause. To only show the person something, use point_at.",
                 properties: ["coordinate": Self.coordinate, "node_id": Self.nodeID],
                 required: [], readOnly: false, isScript: false) { args in
                try Input.requireTrusted()
                let point = try args.nonEmpty("node_id").map { try ui.visiblePoint(try ui.element($0), id: $0) } ?? Self.point(args, "coordinate")
                try Self.claim(.foreground, app: nil)
                Input.move(to: point)
                delay(0.2)
                return ToolResult("Moved the pointer\(Self.elementAt(point, route: .foreground)).")
            },

            Tool(name: "open_app", title: "Open app",
                 description: "Open an app, or make sure it's running. By default it opens in the background and the person's app "
                    + "stays in front; then call get_ui_state with app to see it, and act on it with app or node_id. in_front=true "
                    + "brings it in front of the person instead.",
                 properties: [
                    "app": Self.string("The app's name (as in /Applications, such as \"Safari\") or bundle id."),
                    "in_front": Self.boolean("Bring it in front, over the person's app. Default false (true when background work is off in Settings)."),
                 ],
                 required: ["app"], readOnly: false, isScript: false) { args in
                let name = try args.require("app")
                if args.bool("in_front") ?? !Settings.shared.workInBackground {
                    try Turns.shared.claim([.pointer], for: .current, waitForPerson: true)
                    return ToolResult(try Apps.open(app: name))
                }
                return ToolResult(try Apps.openInBackground(app: name))
            },

            Tool(name: "open_url", title: "Open URL or file",
                 description: "Open a web address, a file or a folder, like double-clicking it, optionally in a given app. By default "
                    + "it opens in the background and the person's app stays in front; in_front=true brings it forward.",
                 properties: ["target": Self.string("A URL (https://…, mailto:…) or a file path (~ is allowed)."),
                              "app": Self.string("Open with this app instead of the default."),
                              "in_front": Self.boolean("Bring it in front, over the person's app. Default false (true when background work is off in Settings).")],
                 required: ["target"], readOnly: false, isScript: false) { args in
                let target = try args.require("target")
                if args.bool("in_front") ?? !Settings.shared.workInBackground {
                    try Turns.shared.claim([.pointer], for: .current, waitForPerson: true)
                    return ToolResult(try Apps.open(target: target, with: args.nonEmpty("app")))
                }
                return ToolResult(try Apps.openInBackground(target: target, with: args.nonEmpty("app")))
            },

            Tool(name: "point_at", title: "Point at",
                 description: "Show the person something without touching it: the blue Baymac pointer glides to an element or a "
                    + "point and pulses there, with an optional note on its label. Nothing is clicked and the person's own pointer "
                    + "doesn't move. For walking someone through an app: say what to look at, point_at it, then do it or let them.",
                 properties: [
                    "node_id": Self.nodeID,
                    "coordinate": Self.coordinate,
                    "note": Self.string("A few words on the pointer's label instead of \"Baymac\", such as \"Click Save\"."),
                    "seconds": Self.number("How long the pointer stays. Default 4, up to 30."),
                 ],
                 required: [], readOnly: true, isScript: false) { args in
                let rect: CGRect
                var label = ""
                var pid: pid_t?
                if let id = args.nonEmpty("node_id") {
                    let element = try ui.element(id)
                    guard let frame = AXUI.frame(element), frame.width > 0 || frame.height > 0 else {
                        throw ToolError("\(id) has no position on screen to point at.")
                    }
                    rect = frame
                    label = " \(id) \(Self.label(element))"
                    pid = AXUI.pid(of: element)
                } else {
                    let point = try Self.point(args, "coordinate")
                    rect = CGRect(x: point.x - 14, y: point.y - 14, width: 28, height: 28)
                    pid = screen.mappingForInput().window?.pid
                }
                let center = CGPoint(x: rect.midX, y: rect.midY)
                let seconds = min(max(args.double("seconds") ?? 4, 1), 30)
                AgentCursor.shared.point(at: center, note: args.nonEmpty("note"), linger: seconds)
                var text = "Pointing at\(label.isEmpty ? " \(Self.describe(args, "coordinate"))" : label)."
                if let top = Windows.topmost(at: center), let pid, top.pid != pid {
                    text += " It's behind \(top.appName)'s window, so the person can't see it there. open_app with in_front=true "
                        + "brings its app forward first."
                }
                return ToolResult(text)
            },

            Tool(name: "say", title: "Say out loud",
                 description: "Speak to the person through the Mac's speakers in a natural system voice, with captions on screen. "
                    + "Returns at once, so you can point_at and click while talking; wait=true returns once it has been said. Speech "
                    + "queues after whatever is already playing, so agents never talk over each other. To teach: say what you're "
                    + "about to do, point_at it, then do it.",
                 properties: [
                    "text": Self.string("What to say. Plain sentences; no markdown."),
                    "voice": Self.string("A voice name (such as Samantha) or a language (such as en-GB). Default: the best installed "
                        + "voice for the person's language. list_voices shows them."),
                    "rate": Self.number("Speed, 0.5 to 2. Default 1."),
                    "wait": Self.boolean("Return only once it has been said. Default false."),
                    "interrupt": Self.boolean("Stop whatever is playing first, instead of queueing after it. Default false."),
                    "captions": Self.boolean("Show the words on screen while speaking. Default true."),
                 ],
                 required: ["text"], readOnly: false, isScript: false, aside: true) { args in
                try Self.requireSpeech()
                let text = try args.require("text").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { throw ToolError("Nothing to say.") }
                guard text.count <= 10_000 else { throw ToolError("That's too long to say at once (\(text.count) characters); split it up.") }
                var voice: AVSpeechSynthesisVoice?
                if let name = args.nonEmpty("voice") {
                    guard let found = Voice.voice(named: name) else {
                        throw ToolError("No voice \"\(name)\" on this Mac. list_voices shows the ones there are.")
                    }
                    voice = found
                }
                if args.bool("interrupt") == true { Voice.shared.stop() }
                let queued = Voice.shared.isBusy
                let ticket = Voice.shared.say(text, voice: voice, rate: args.double("rate").map { min(max($0, 0.5), 2) },
                                              caption: args.bool("captions") ?? true)
                if args.bool("wait") == true {
                    let finished = ticket.wait(timeout: min(600, 15 + Double(text.count) * 0.2))
                    if !finished { return ToolResult("Still speaking; carry on.") }
                    return ToolResult(ticket.stopped ? "Stopped before the end." : "Said it.")
                }
                return ToolResult("Speaking\(queued ? ", after what's already playing" : "") (\(text.count) characters).")
            },

            Tool(name: "play_audio", title: "Play audio",
                 description: "Play audio through the Mac's speakers: speech from your own text-to-speech, a sound, music. Send the "
                    + "bytes as base64 (WAV, MP3, M4A/AAC, AIFF, CAF, FLAC, or raw 16-bit PCM), or a URL to fetch. Returns at once; "
                    + "clips queue and play back to back without gaps, so to stream, send raw pcm16 pieces one after another as "
                    + "they arrive.",
                 properties: [
                    "data": Self.string("The audio, base64-encoded (a data: URL is fine too)."),
                    "url": Self.string("Or an http(s) address to fetch the audio from."),
                    "format": Self.string("auto (default): told from the bytes. pcm16 for raw signed 16-bit little-endian samples.",
                                          values: ["auto", "wav", "mp3", "m4a", "aac", "aiff", "caf", "flac", "pcm16"]),
                    "sample_rate": Self.number("For pcm16: samples per second. Default 24000."),
                    "channels": Self.integer("For pcm16: 1 or 2. Default 1.", minimum: 1, maximum: 2),
                    "caption": Self.string("Words to show on screen while it plays, such as what it says."),
                    "wait": Self.boolean("Return only once it has played. Default false."),
                    "interrupt": Self.boolean("Stop whatever is playing first. Default false."),
                 ],
                 required: [], readOnly: false, isScript: false, aside: true) { args in
                try Self.requireSpeech()
                let data = try Self.audioData(args)
                let buffers = try Voice.decode(data, format: args.string("format"), sampleRate: args.double("sample_rate"),
                                               channels: args.int("channels"))
                let seconds = buffers.reduce(0) { $0 + Double($1.frameLength) / $1.format.sampleRate }
                if args.bool("interrupt") == true { Voice.shared.stop() }
                let queued = Voice.shared.isBusy
                let ticket = Voice.shared.play(buffers, caption: args.nonEmpty("caption"))
                if args.bool("wait") == true {
                    _ = ticket.wait(timeout: min(900, seconds + 30))
                    return ToolResult(ticket.stopped ? "Stopped before the end." : "Played \(String(format: "%.1f", seconds)) seconds of audio.")
                }
                return ToolResult("Playing \(String(format: "%.1f", seconds)) seconds of audio\(queued ? ", after what's already playing" : "").")
            },

            Tool(name: "stop_audio", title: "Stop audio",
                 description: "Stop speaking and playing audio now, and drop anything queued.",
                 properties: [:], required: [], readOnly: false, isScript: false, aside: true) { _ in
                Voice.shared.stop()
                return ToolResult("Stopped.")
            },

            Tool(name: "list_voices", title: "List voices",
                 description: "The voices say can use on this Mac, best first for each language.",
                 properties: [:], required: [], readOnly: true, isScript: false, aside: true) { _ in
                ToolResult(Voice.describeVoices())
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
                 description: "Wait a fixed time, such as before trying again for a turn. To wait for an app or page, use wait_for: it returns "
                    + "as soon as it's ready.",
                 properties: ["seconds": Self.number("Up to 60. Default 1.")], required: [], readOnly: true, isScript: false,
                 aside: true) { [weak self] args in
                let seconds = min(max(args.double("seconds") ?? 1, 0), 60)
                let start = self?.currentEpoch
                let end = Date().addingTimeInterval(seconds)
                while Date() < end, self?.currentEpoch == start { delay(0.1) }
                return ToolResult("Waited \(String(format: "%.1f", seconds)) seconds.")
            },

            Tool(name: "wait_for", title: "Wait for",
                 description: "Wait until some text appears in an app, until some text goes away, or with neither, until the app has "
                    + "finished loading and stopped changing. Returns as soon as it happens, and fails when time runs out. Use it "
                    + "instead of guessing with wait.",
                 properties: [
                    "text": Self.string("Wait for this text to appear in a name or value (case-insensitive, scrolled-away parts included)."),
                    "gone": Self.string("Wait for this text to go away, such as Loading."),
                    "app": Self.appArgument,
                    "window": Self.windowArgument,
                    "timeout_seconds": Self.number("Default 10, up to 60."),
                 ],
                 required: [], readOnly: true, isScript: false, aside: true) { [weak self] args in
                try Input.requireTrusted()
                let (app, window) = try Self.target(args)
                let epoch = self?.currentEpoch
                return try Settle.waitFor(text: args.nonEmpty("text"), gone: args.nonEmpty("gone"), pid: app.processIdentifier,
                                          windowID: args.nonEmpty("window"), window: window?.ref.id,
                                          timeout: min(max(args.double("timeout_seconds") ?? 10, 0.5), 60)) {
                    self == nil || self?.currentEpoch != epoch
                }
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
                    + "Saves round trips: for example click a field, type_text, press_key return, wait_for, then get_ui_state.",
                 properties: [
                    "steps": ["type": "array", "minItems": 1, "maxItems": 50,
                              "description": "The calls, each {\"tool\": name, \"arguments\": {…}}.",
                              "items": ["type": "object",
                                        "properties": ["tool": ["type": "string"], "arguments": ["type": "object"]],
                                        "required": ["tool"]] as [String: Any]] as [String: Any],
                    "stop_on_error": Self.boolean("Default true."),
                 ],
                 required: ["steps"], readOnly: false, isScript: false, aside: true) { [weak self] args in
                guard let self else { return ToolResult("Stopped.") }
                guard let steps = args.array("steps"), !steps.isEmpty else { throw ToolError("batch needs steps.") }
                let stopOnError = args.bool("stop_on_error") ?? true
                let start = self.currentEpoch
                var combined = ToolResult(text: [])
                // Keeps this agent's turn through the steps that wait, so another agent doesn't cut in halfway.
                let caller = Caller.current
                let keepTurn = DispatchSource.makeTimerSource(queue: .global())
                keepTurn.schedule(deadline: .now() + 4, repeating: 4)
                keepTurn.setEventHandler { Turns.shared.touch(caller) }
                keepTurn.resume()
                defer { keepTurn.cancel() }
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
                    var result = self.perform(tool, Args(step["arguments"] as? [String: Any] ?? [:]), epoch: start, inBatch: true)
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

    private static func display(_ name: String) throws -> Display {
        let displays = Screen.shared.displays()
        guard let display = displays.first(where: { $0.name.lowercased() == name.lowercased() })
                ?? displays.first(where: { $0.name.lowercased().contains(name.lowercased()) }) else {
            throw ToolError("No display \"\(name)\". Displays: \(displays.map(\.name).joined(separator: ", ")).")
        }
        return display
    }

    private static func modifiers(_ text: String?) throws -> [KeyCombo.Modifier] {
        guard let text, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        guard let combo = KeyCombo.parse(text), combo.keyCode == nil else {
            throw ToolError("modifiers must be keys like shift, cmd, ctrl or option, got \"\(text)\".")
        }
        return combo.modifiers
    }

    private static func point(_ args: Args, _ key: String) throws -> CGPoint {
        guard let values = try args.numbers(key, count: 2) else {
            throw ToolError("Give name or node_id where the tool takes them, or \(key) as [x, y] in screenshot pixels.")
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

    /// What's under a point, so an agent can tell whether it hit what it meant to. In the background that's in the
    /// target app's window, even where another window covers it.
    private static func elementAt(_ point: CGPoint, route: Route) -> String {
        guard Input.isTrusted else { return "" }
        var element: AXUIElement?
        let root: AXUIElement
        if case let .background(window) = route { root = AXUIElementCreateApplication(window.pid) } else { root = AXUIElementCreateSystemWide() }
        guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &element) == .success,
              let element else { return "" }
        // The app answers for its topmost window there, which may be covering the one that was clicked.
        if case let .background(window) = route, Windows.window(of: element)?.id != window.id { return "" }
        return " (on \(AXUI.shared.id(for: element)) \(label(element)))"
    }

    // MARK: Turns and delivery

    /// How a pointer action reaches its app.
    enum Route {
        /// Straight to this window, without the shared pointer.
        case background(WindowRef)
        /// With the shared pointer, at the front.
        case foreground
    }

    /// Whether a look names an app, which puts it in that app's window's own pixels.
    private static func scoped(_ args: Args) -> Bool {
        args.nonEmpty("app") != nil && Settings.shared.workInBackground
    }

    private static func requestedDelivery(_ args: Args) throws -> String {
        let delivery = args.string("delivery") ?? "auto"
        guard ["auto", "background", "foreground"].contains(delivery) else {
            throw ToolError("delivery must be auto, background or foreground.")
        }
        if delivery == "background", !Settings.shared.workInBackground {
            throw ToolError("Working in the background is turned off in Baymac's settings. Use delivery=foreground.")
        }
        return delivery
    }

    /// Whether keys go straight to their app, rather than to the front with the shared keyboard.
    private static func inBackground(_ args: Args, hasTarget: Bool) -> Bool {
        let delivery = (try? requestedDelivery(args)) ?? "auto"
        if delivery == "foreground" || !Settings.shared.workInBackground { return false }
        return delivery == "background" || hasTarget
    }

    /// Picks how a pointer action at `point` reaches its app: the window the agent is looking at, the element's
    /// window, or whatever window is on top there. The menu bar, the Dock and Baymac's own windows need the pointer.
    private static func route(_ args: Args, at point: CGPoint, element: AXUIElement?) throws -> Route {
        let delivery = try requestedDelivery(args)
        if delivery == "foreground" || !Settings.shared.workInBackground { return .foreground }
        var window: WindowRef?
        if let element {
            window = Windows.window(of: element)
        } else if let scoped = Screen.shared.mappingForInput().window {
            window = Windows.info(scoped.id) ?? scoped
        } else {
            window = Windows.topmost(at: point)
        }
        if let window, window.frame.insetBy(dx: -2, dy: -2).contains(point), Windows.takesBackgroundInput(window) {
            return .background(window)
        }
        if delivery == "background" {
            throw ToolError("Baymac can't reach that point without the shared pointer (it isn't inside an app's window, or the "
                + "app doesn't take input in the background). Use delivery=foreground.")
        }
        return .foreground
    }

    /// Waits its turn for a pointer action: the shared pointer needs the person to pause and no other agent on it;
    /// the background needs only the app, and the person's pause only when the app is the one they're using.
    private static func claim(_ route: Route, app: pid_t?) throws {
        switch route {
        case let .background(window):
            try Turns.shared.claim([.app(window.pid)], for: .current, waitForPerson: window.pid == BackgroundInput.frontmostPID())
        case .foreground:
            var resources: Set<Turns.Resource> = [.pointer]
            let target = app ?? BackgroundInput.frontmostPID()
            if let target { resources.insert(.app(target)) }
            try Turns.shared.claim(resources, for: .current, waitForPerson: true)
        }
    }

    /// Takes a turn on one app, for work that doesn't use the pointer, such as accessibility actions.
    private static func claimApp(_ pid: pid_t) throws {
        try Turns.shared.claim([.app(pid)], for: .current, waitForPerson: pid == BackgroundInput.frontmostPID())
    }

    /// Clicks along a route; returns how, for the result.
    private static func click(_ route: Route, at point: CGPoint, element: AXUIElement?, button: CGMouseButton, count: Int,
                              modifiers: [KeyCombo.Modifier]) throws -> String {
        switch route {
        case let .background(window):
            BackgroundInput.guarded(target: window.pid) {
                BackgroundInput.click(window, at: point, button: button, count: count, modifiers: modifiers)
            }
            return " in \(window.appName), in the background"
        case .foreground:
            try uncover(at: point, element: element)
            Input.click(at: point, button: button, count: count, modifiers: modifiers)
            return ""
        }
    }

    /// Before the shared pointer acts on the window the agent means (the element's, or the one its screenshot
    /// shows), brings that window up if another window covers the spot, so the pointer doesn't land there.
    private static func uncover(at point: CGPoint, element: AXUIElement?) throws {
        guard let intended = element.flatMap(Windows.window(of:)) ?? Screen.shared.mappingForInput().window,
              let top = Windows.topmost(at: point), top.id != intended.id else { return }
        let windows = AXUI.value(AXUIElementCreateApplication(intended.pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
        let others = Set(windows.compactMap(Windows.id(of:))).subtracting([intended.id])
        // The window's own sheets and popovers may cover it; another app or another of the app's windows may not.
        func covers(_ window: WindowRef) -> Bool { window.pid != intended.pid || others.contains(window.id) }
        guard covers(top) else { return }
        if let app = NSRunningApplication(processIdentifier: intended.pid) { Apps.bringForward(app) }
        for window in windows where Windows.id(of: window) == intended.id {
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
        for _ in 0..<15 {
            delay(0.1)
            if let now = Windows.topmost(at: point), !covers(now) { return }
        }
        throw ToolError("That spot is covered by \(top.appName)'s window, and \(intended.appName) couldn't be brought in front "
            + "of it, so nothing was clicked.")
    }

    /// Pastes into an app in the background, through the clipboard, which it then puts back.
    private static func pasteInBackground(_ text: String, pid: pid_t, window: WindowRef?) {
        let previous = Apps.readClipboard()
        Apps.writeClipboard(text)
        delay(0.05)
        let combo = KeyCombo.parse("cmd+v")!
        if let window { BackgroundInput.focus(window) }
        if AXUI.shared.pressMenuShortcut(combo, pid: pid) == nil {
            BackgroundInput.press(combo, times: 1, pid: pid, window: window)
        }
        delay(0.4)
        if !previous.isEmpty { Apps.writeClipboard(previous) }
    }

    // MARK: Audio

    private static func requireSpeech() throws {
        guard Settings.shared.allowSpeech else { throw ToolError("Talking is turned off in Baymac's settings.") }
    }

    /// The bytes of play_audio: base64 data, or a fetched URL, up to 25 MB.
    private static func audioData(_ args: Args) throws -> Data {
        let limit = 25 * 1024 * 1024
        if var text = args.nonEmpty("data") {
            if text.hasPrefix("data:"), let comma = text.firstIndex(of: ",") { text = String(text[text.index(after: comma)...]) }
            guard let data = Data(base64Encoded: text, options: .ignoreUnknownCharacters), !data.isEmpty else {
                throw ToolError("data isn't valid base64.")
            }
            return data
        }
        guard let address = args.nonEmpty("url") else { throw ToolError("Give the audio as data (base64) or url.") }
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw ToolError("url must be an http or https address.")
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("Baymac", forHTTPHeaderField: "User-Agent")
        let done = DispatchSemaphore(value: 0)
        var body: Data?
        var failure: String?
        URLSession.shared.dataTask(with: request) { data, response, error in
            defer { done.signal() }
            if let error { failure = error.localizedDescription; return }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                failure = "the server answered \(http.statusCode)"; return
            }
            body = data
        }.resume()
        if done.wait(timeout: .now() + 35) == .timedOut { throw ToolError("Fetching the audio timed out.") }
        if let failure { throw ToolError("Couldn't fetch the audio: \(failure).") }
        guard let body, !body.isEmpty else { throw ToolError("The address returned no audio.") }
        guard body.count <= limit else { throw ToolError("That audio is over 25 MB.") }
        return body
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
