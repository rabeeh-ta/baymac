import AppKit

/// Running apps, opening things, the clipboard, and running scripts.
enum Apps {
    /// The app a tool means: a pid, a bundle id or a name, else the frontmost app.
    static func resolve(_ query: String?) throws -> NSRunningApplication {
        let running = onMain { NSWorkspace.shared.runningApplications }
        guard let query = query?.trimmingCharacters(in: .whitespaces), !query.isEmpty else {
            if let frontmost = onMain({ NSWorkspace.shared.frontmostApplication }) { return frontmost }
            throw ToolError("No app is frontmost. Pass app with a name.")
        }
        if let pid = pid_t(query), let app = running.first(where: { $0.processIdentifier == pid }) { return app }
        let lower = query.lowercased()
        if let app = running.first(where: { $0.bundleIdentifier?.lowercased() == lower }) { return app }
        if let app = running.first(where: { $0.localizedName?.lowercased() == lower }) { return app }
        let regular = running.filter { $0.activationPolicy == .regular }
        if let app = regular.first(where: { $0.localizedName?.lowercased().hasPrefix(lower) == true }) { return app }
        if let app = running.first(where: { $0.localizedName?.lowercased().contains(lower) == true }) { return app }
        throw ToolError("No running app matches \"\(query)\". list_apps shows what's running; open_app starts one.")
    }

    static func list() -> String {
        let apps = onMain { NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular } }
        var lines = ["Running apps (name · bundle id · pid · state), then their windows:"]
        for app in apps {
            var state: [String] = []
            if app.isActive { state.append("frontmost") }
            if app.isHidden { state.append("hidden") }
            lines.append("\(app.localizedName ?? "?") · \(app.bundleIdentifier ?? "-") · \(app.processIdentifier)"
                + (state.isEmpty ? "" : " · " + state.joined(separator: ", ")))
            guard Input.isTrusted else { continue }
            let element = AXUIElementCreateApplication(app.processIdentifier)
            for window in AXUI.value(element, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
                let title = AXUI.string(window, kAXTitleAttribute) ?? ""
                let minimized = (AXUI.value(window, kAXMinimizedAttribute) as? Bool) == true
                lines.append("  window \(AXUI.shared.id(for: window)) \"\(title.cell(limit: 80))\"" + (minimized ? " (minimized)" : ""))
            }
        }
        lines.append("")
        lines.append("Displays:")
        let target = Screen.shared.targetDisplay()
        for display in Screen.shared.displays() {
            let frame = display.frame
            lines.append("  \(display.name) · \(Int(frame.width))x\(Int(frame.height)) points at (\(Int(frame.minX)), \(Int(frame.minY)))"
                + (display.id == target.id ? " · current" : ""))
        }
        if !Input.isTrusted { lines.append("(Window lists need Accessibility permission.)") }
        return lines.joined(separator: "\n")
    }

    static func open(app name: String) throws -> String {
        for flag in ["-a", "-b"] {
            let result = run("/usr/bin/open", [flag, name], timeout: 20)
            guard result.status == 0 else { continue }
            // macOS may leave a background launcher's app behind the current one; bring it forward.
            var target: NSRunningApplication?
            for attempt in 0..<40 {
                if target == nil { target = try? resolve(name) }
                if let target {
                    if target.isActive { break }
                    if attempt % 5 == 0 { bringForward(target) }
                }
                delay(0.1)
            }
            delay(0.2)
            let front = onMain { NSWorkspace.shared.frontmostApplication }
            let frontName = front?.localizedName ?? "?"
            if let target, front?.processIdentifier == target.processIdentifier {
                return "Opened \(target.localizedName ?? name); it is the frontmost app."
            }
            return "Opened \(name), but \(frontName) is still in front. Keys go to \(frontName); click inside \(name)'s window "
                + "or call open_app again before pressing keys."
        }
        throw ToolError("Couldn't find an app called \"\(name)\". Use its name as in /Applications, or its bundle id.")
    }

    /// Opens an app without bringing it forward, so the person's app stays in front. Some apps put themselves in
    /// front as they launch; then the person's app goes back in front, unless the person has started using the new one.
    static func openInBackground(app name: String) throws -> String {
        if let running = try? resolve(name), !running.isTerminated, Windows.main(of: running.processIdentifier) != nil {
            return "\(running.localizedName ?? name) is already open, in the \(running.isActive ? "front" : "background"). "
                + "get_ui_state with app shows it."
        }
        for flag in ["-a", "-b"] {
            let prior = BackgroundInput.frontmostPID()
            let start = Turns.now
            let result = run("/usr/bin/open", ["-g", flag, name], timeout: 20)
            guard result.status == 0 else { continue }
            var target: NSRunningApplication?
            for _ in 0..<50 {
                if target == nil { target = try? resolve(name) }
                if let target, Windows.main(of: target.processIdentifier) != nil { break }
                delay(0.1)
            }
            let shown = target?.localizedName ?? name
            if let target, let prior, prior != target.processIdentifier,
               BackgroundInput.frontmostPID() == target.processIdentifier, !Turns.shared.personActed(since: start),
               let previous = NSRunningApplication(processIdentifier: prior) {
                bringForward(previous)
            }
            let window = target.flatMap { Windows.main(of: $0.processIdentifier) } != nil
                ? "get_ui_state with app shows its window." : "It has no window yet; wait a moment, then get_ui_state with app."
            return "Opened \(shown) in the background; the person's app stays in front. \(window)"
        }
        throw ToolError("Couldn't find an app called \"\(name)\". Use its name as in /Applications, or its bundle id.")
    }

    /// Opens a URL or file without bringing its app forward.
    static func openInBackground(target: String, with app: String?) throws -> String {
        var arguments = ["-g"]
        if let app, !app.isEmpty { arguments += ["-a", app] }
        let expanded = (target as NSString).expandingTildeInPath
        arguments.append(target.contains("://") ? target : expanded)
        let prior = BackgroundInput.frontmostPID()
        let start = Turns.now
        let result = run("/usr/bin/open", arguments, timeout: 20)
        guard result.status == 0 else { throw ToolError("open failed: \(result.output.cell(limit: 300))") }
        delay(0.6)
        if let prior, BackgroundInput.frontmostPID() != prior, !Turns.shared.personActed(since: start),
           let previous = NSRunningApplication(processIdentifier: prior) {
            bringForward(previous)
        }
        return "Opened \(target)\(app.map { " in \($0)" } ?? "") in the background; the person's app stays in front."
    }

    /// Makes an app frontmost, with the accessibility switch as a fallback when activation is refused.
    static func bringForward(_ app: NSRunningApplication) {
        onMain {
            if #available(macOS 14.0, *) {
                _ = app.activate(options: [.activateAllWindows])
            } else {
                _ = app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
            }
        }
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }

    static func open(target: String, with app: String?) throws -> String {
        var arguments: [String] = []
        if let app, !app.isEmpty { arguments += ["-a", app] }
        let expanded = (target as NSString).expandingTildeInPath
        arguments.append(target.contains("://") ? target : expanded)
        let result = run("/usr/bin/open", arguments, timeout: 20)
        guard result.status == 0 else { throw ToolError("open failed: \(result.output.cell(limit: 300))") }
        delay(0.5)
        return "Opened \(target)\(app.map { " in \($0)" } ?? "")."
    }

    // MARK: Clipboard

    static func readClipboard() -> String {
        onMain { NSPasteboard.general.string(forType: .string) } ?? ""
    }

    static func writeClipboard(_ text: String) {
        onMain {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    // MARK: Processes

    struct ProcessResult {
        let status: Int32
        let output: String
        let timedOut: Bool
    }

    /// Runs a program, collecting stdout and stderr together, and stops it after `timeout` seconds.
    static func run(_ tool: String, _ arguments: [String], input: String? = nil, timeout: TimeInterval,
                    directory: String? = nil) -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath) }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let inputPipe = Pipe()
        process.standardInput = input == nil ? FileHandle.nullDevice : inputPipe

        var output = Data()
        let outputLock = NSLock()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                // End of output.
                handle.readabilityHandler = nil
                return
            }
            outputLock.lock()
            if output.count < 4_000_000 { output.append(data) }
            outputLock.unlock()
        }
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            return ProcessResult(status: -1, output: "Couldn't start \(tool): \(error.localizedDescription)", timedOut: false)
        }
        if let input {
            inputPipe.fileHandleForWriting.write(Data(input.utf8))
            try? inputPipe.fileHandleForWriting.close()
        }
        var timedOut = false
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            if finished.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 2)
            }
        }
        // Let the last of the output arrive. A background child can keep the pipe open, so don't wait for its end.
        delay(0.1)
        pipe.fileHandleForReading.readabilityHandler = nil
        outputLock.lock()
        let text = String(decoding: output, as: UTF8.self)
        outputLock.unlock()
        return ProcessResult(status: process.isRunning ? -1 : process.terminationStatus, output: text, timedOut: timedOut)
    }

    static func shell(_ command: String, timeout: TimeInterval, directory: String?) -> ToolResult {
        // A login shell, so PATH matches the user's terminal.
        let result = run("/bin/zsh", ["-l", "-c", command], timeout: timeout, directory: directory ?? NSHomeDirectory())
        var text = result.timedOut ? "Stopped after \(Int(timeout)) seconds (timeout).\n" : "exit code \(result.status)\n"
        text += result.output.isEmpty ? "(no output)" : result.output.clipped()
        return ToolResult(text: [text], isError: result.timedOut || result.status != 0)
    }

    static func appleScript(_ script: String, javascript: Bool, timeout: TimeInterval) -> ToolResult {
        let arguments = javascript ? ["-l", "JavaScript", "-"] : ["-"]
        let result = run("/usr/bin/osascript", arguments, input: script, timeout: timeout)
        if result.timedOut { return ToolResult(text: ["Stopped after \(Int(timeout)) seconds (timeout)."], isError: true) }
        let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.status != 0 {
            var message = output.isEmpty ? "The script failed." : output.clipped()
            if output.contains("-1743") || output.lowercased().contains("not authorized") {
                message += "\nmacOS blocked Baymac from controlling that app. Ask the user to allow it in System Settings › Privacy & Security › Automation."
            }
            return ToolResult(text: [message], isError: true)
        }
        return ToolResult(output.isEmpty ? "Done (no result)." : output.clipped())
    }
}
