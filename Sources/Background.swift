import AppKit
import ApplicationServices
import Carbon.HIToolbox

// Background input: clicks, keys, scrolls and drags sent to one app's process instead of the shared mouse and
// keyboard, so the person's pointer stays where it is and their app stays in front.
//
// The recipe follows Cua Driver (github.com/trycua/cua, MIT © Cua AI, Inc.) and kwwk-computer-use-core
// (github.com/EYHN/kwwk-computer-use-core, MIT © EYHN): events posted to a pid carry the target window's number,
// its window-local location, and go through SkyLight's per-process path when it's there. The target window is
// told it's focused without being raised (yabai's focus-without-raise).

/// A window as the window server knows it, with its frame in global points (origin at the top left of the main
/// display, the space CGEvent and accessibility use).
struct WindowRef {
    let pid: pid_t
    let id: CGWindowID
    let frame: CGRect
    let title: String
    let layer: Int

    var appName: String { NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)" }

    func local(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - frame.minX, y: point.y - frame.minY) }
}

/// A window an agent picked by its id, as an accessibility element and as the window server knows it.
struct ChosenWindow {
    let element: AXUIElement
    let ref: WindowRef
}

enum Windows {
    /// The window with an id from list_apps. Fails when it's closed, rather than settling for another one.
    static func chosen(_ id: String) throws -> ChosenWindow {
        let element = try AXUI.shared.element(id)
        guard AXUI.string(element, kAXRoleAttribute) == kAXWindowRole as String else {
            throw ToolError("\(id) isn't a window. list_apps shows each app's windows with their ids.")
        }
        guard let number = self.id(of: element), let ref = info(number) else {
            throw ToolError("Window \(id) is closed or can't be shown. list_apps shows the windows there are.")
        }
        return ChosenWindow(element: element, ref: ref)
    }

    /// Windows on screen, front to back.
    static func onScreen() -> [WindowRef] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[CFString: Any]] else { return [] }
        return list.compactMap(ref)
    }

    static func info(_ id: CGWindowID) -> WindowRef? {
        guard id != 0, let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[CFString: Any]] else { return nil }
        return list.first.flatMap(ref)
    }

    private static func ref(_ entry: [CFString: Any]) -> WindowRef? {
        guard let pid = entry[kCGWindowOwnerPID] as? pid_t, let number = entry[kCGWindowNumber] as? Int,
              let bounds = entry[kCGWindowBounds] as? [String: Any],
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
        if let alpha = entry[kCGWindowAlpha] as? Double, alpha <= 0 { return nil }
        return WindowRef(pid: pid, id: CGWindowID(number), frame: frame, title: entry[kCGWindowName] as? String ?? "",
                         layer: entry[kCGWindowLayer] as? Int ?? 0)
    }

    /// The window the person sees at a point: the frontmost one there that takes clicks, Baymac's own overlays left
    /// out. Some windows over everything are invisible and let clicks through (the Dock keeps a full-screen one),
    /// so accessibility, which hit-tests what's really there, picks the app; the window list picks its window.
    static func topmost(at point: CGPoint) -> WindowRef? {
        let own = getpid()
        let candidates = onScreen().filter { $0.pid != own && $0.layer < 1000 && $0.frame.contains(point) }
        var element: AXUIElement?
        if AXUIElementCopyElementAtPosition(hitTester, Float(point.x), Float(point.y), &element) == .success, let element,
           let pid = AXUI.pid(of: element), pid != own, let window = candidates.first(where: { $0.pid == pid }) {
            return window
        }
        return candidates.first { !isDockOverlay($0) }
    }

    /// Asks with a short timeout, so an app that has stopped responding doesn't hold everything up.
    private static let hitTester: AXUIElement = {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.5)
        return systemWide
    }()

    /// The Dock's invisible full-screen window, which sits over every app.
    private static func isDockOverlay(_ window: WindowRef) -> Bool {
        guard NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier == "com.apple.dock" else { return false }
        return NSScreen.screens.contains { $0.frame.size == window.frame.size }
    }

    /// The frontmost window of `pid` that contains `point`.
    static func window(of pid: pid_t, at point: CGPoint) -> WindowRef? {
        onScreen().first { $0.pid == pid && $0.frame.contains(point) }
    }

    private typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let getWindow: GetWindowFn? = SkyLight.symbol("_AXUIElementGetWindow", as: GetWindowFn.self)

    /// The window number behind an accessibility window.
    static func id(of window: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        guard let getWindow, getWindow(window, &id) == .success, id != 0 else { return nil }
        return id
    }

    /// The window an element is in, when it's in one.
    static func window(of element: AXUIElement) -> WindowRef? {
        let role = AXUI.string(element, kAXRoleAttribute) ?? ""
        let axWindow: AXUIElement?
        if role == kAXWindowRole as String {
            axWindow = element
        } else if let value = AXUI.value(element, kAXWindowAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() {
            axWindow = (value as! AXUIElement)
        } else {
            axWindow = nil
        }
        if let axWindow, let id = id(of: axWindow), let ref = info(id) { return ref }
        // Elements outside a window (a menu, a popover) belong to whatever window of the app is under them.
        guard let pid = AXUI.pid(of: element), let frame = AXUI.frame(element) else { return nil }
        return window(of: pid, at: CGPoint(x: frame.midX, y: frame.midY))
    }

    /// The window to work in for an app: its focused window, else its main window, else its frontmost window.
    static func main(of pid: pid_t) -> WindowRef? {
        let app = AXUIElementCreateApplication(pid)
        for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let value = AXUI.value(app, attribute), CFGetTypeID(value) == AXUIElementGetTypeID(),
               let id = id(of: value as! AXUIElement), let ref = info(id), ref.frame.width > 1 {
                return ref
            }
        }
        return onScreen().first { $0.pid == pid && $0.layer == 0 && $0.frame.width > 1 && $0.frame.height > 1 }
    }

    /// Whether a window belongs to an ordinary app, rather than the Dock, the menu bar or another part of macOS
    /// that only takes the real pointer.
    static func takesBackgroundInput(_ window: WindowRef) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: window.pid) else { return false }
        // Ordinary, floating and modal windows. Open menus (layer 101) track the real pointer.
        return app.activationPolicy == .regular && window.layer < 20
    }

    /// One window's picture, even when other windows cover it. Not on another Space or minimized.
    static func capture(_ window: WindowRef) throws -> CGImage {
        try Screen.requireRecording()
        return try Screen.runScreencapture(["-x", "-o", "-t", "png", "-l", String(window.id)])
    }
}

/// Private SkyLight and HIServices functions, looked up at run time. Each is nil where macOS lacks it, and
/// callers fall back to public API.
enum SkyLight {
    private static let loaded: Bool = {
        dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_GLOBAL) != nil
    }()

    static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        _ = loaded
        guard let pointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        return unsafeBitCast(pointer, to: type)
    }

    private typealias PostToPidFn = @convention(c) (pid_t, CGEvent) -> Void
    private typealias SetWindowLocationFn = @convention(c) (CGEvent, CGPoint) -> Void
    private typealias ConnectionFn = @convention(c) () -> UInt32
    private typealias WindowOwnerFn = @convention(c) (UInt32, UInt32, UnsafeMutablePointer<UInt32>) -> Int32
    private typealias ConnectionPSNFn = @convention(c) (UInt32, UnsafeMutableRawPointer) -> Int32
    private typealias ProcessForPIDFn = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32
    private typealias PostEventRecordFn = @convention(c) (UnsafeRawPointer, UnsafePointer<UInt8>) -> Int32

    private static let postToPidFn = symbol("SLEventPostToPid", as: PostToPidFn.self)
    private static let setWindowLocationFn = symbol("CGEventSetWindowLocation", as: SetWindowLocationFn.self)
    private static let connectionFn = symbol("CGSMainConnectionID", as: ConnectionFn.self)
    private static let windowOwnerFn = symbol("SLSGetWindowOwner", as: WindowOwnerFn.self)
    private static let connectionPSNFn = symbol("SLSGetConnectionPSN", as: ConnectionPSNFn.self)
    private static let processForPIDFn = symbol("GetProcessForPID", as: ProcessForPIDFn.self)
    private static let postEventRecordFn = symbol("SLPSPostEventRecordTo", as: PostEventRecordFn.self)

    /// Posts to one process: through SkyLight's per-process path, which Chromium accepts, else the public one.
    static func post(_ event: CGEvent, to pid: pid_t) {
        if let postToPidFn {
            postToPidFn(pid, event)
        } else {
            event.postToPid(pid)
        }
    }

    /// Where the event lands inside its window, in window points from the top left.
    static func setWindowLocation(_ event: CGEvent, _ point: CGPoint) {
        setWindowLocationFn?(event, point)
    }

    /// Tells the app that owns `window` it is active with that window focused, without raising it or taking key
    /// focus from the person's app. Clicks and keys sent to the app afterwards are handled as in a key window.
    @discardableResult
    static func focusWithoutRaise(pid: pid_t, window: CGWindowID) -> Bool {
        guard let postEventRecordFn, var psn = psn(pid: pid, window: window) else { return false }
        var record = [UInt8](repeating: 0, count: 0xF8)
        record[0x04] = 0xF8
        record[0x08] = 0x0D                       // an AppKit-defined event
        for index in 0..<4 { record[0x3C + index] = UInt8((window >> (8 * UInt32(index))) & 0xFF) }
        record[0x8A] = 0x01                       // application activated
        let status = psn.withUnsafeMutableBytes { psnBytes in
            record.withUnsafeBufferPointer { postEventRecordFn(psnBytes.baseAddress!, $0.baseAddress!) }
        }
        return status == 0
    }

    /// The process serial number of the window's owner, eight bytes.
    private static func psn(pid: pid_t, window: CGWindowID) -> [UInt8]? {
        var psn = [UInt8](repeating: 0, count: 8)
        if let connectionFn, let windowOwnerFn, let connectionPSNFn {
            var owner: UInt32 = 0
            if windowOwnerFn(connectionFn(), window, &owner) == 0,
               psn.withUnsafeMutableBytes({ connectionPSNFn(owner, $0.baseAddress!) }) == 0 {
                return psn
            }
        }
        if let processForPIDFn, psn.withUnsafeMutableBytes({ processForPIDFn(pid, $0.baseAddress!) }) == 0 {
            return psn
        }
        return nil
    }
}

/// What a background app is built with, which changes how it wants its events.
enum AppKind {
    private static let lock = NSLock()
    private static var chromiumCache: [pid_t: Bool] = [:]

    private static let chromiumBundles: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary", "com.brave.Browser",
        "com.microsoft.edgemac", "company.thebrowser.Browser", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
        "org.chromium.Chromium",
    ]

    /// Chrome, other Chromium browsers and Electron apps (Slack, VS Code, Discord…).
    static func isChromium(_ pid: pid_t) -> Bool {
        lock.lock()
        if let known = chromiumCache[pid] {
            lock.unlock()
            return known
        }
        lock.unlock()
        let app = NSRunningApplication(processIdentifier: pid)
        var result = chromiumBundles.contains(app?.bundleIdentifier ?? "")
        if !result, let bundle = app?.bundleURL {
            let frameworks = bundle.appendingPathComponent("Contents/Frameworks")
            let names = (try? FileManager.default.contentsOfDirectory(atPath: frameworks.path)) ?? []
            result = names.contains { name in
                ["Electron Framework", "Chromium Framework", "Chromium Embedded Framework", "Chrome Framework"]
                    .contains { name.hasPrefix($0) }
            }
        }
        lock.lock()
        chromiumCache[pid] = result
        lock.unlock()
        return result
    }
}

/// Clicks, scrolls, drags and keys sent to one app.
enum BackgroundInput {
    // MARK: Pointer

    static func click(_ window: WindowRef, at point: CGPoint, button: CGMouseButton, count: Int,
                      modifiers: [KeyCombo.Modifier]) {
        let chromium = AppKind.isChromium(window.pid)
        let flags = KeyCombo(keyCode: nil, modifiers: modifiers).flags
        let group = clickGroup()
        let (down, up) = types(for: button)
        showPointer(window, at: point)
        prepare(window)
        press(modifiers: modifiers, isDown: true, pid: window.pid, window: window.id)

        // Left clicks follow Cua Driver's background recipe for every app, AppKit ones included: a stamped move,
        // an off-screen primer click the app throws away (it opens Chromium's gate for user input, and settles an
        // inactive AppKit window's first-mouse handling), then the click itself.
        let left = button == .left
        let subtype: Int64 = left ? 3 : 0
        post(.mouseMoved, window, at: point, button: button, number: 2, state: 0, subtype: subtype, flags: flags, group: group)
        delay(0.015)
        if left {
            let away = CGPoint(x: -1, y: -1)
            post(.leftMouseDown, window, at: away, local: away, button: button, number: 1, state: 1, subtype: 3, flags: flags, group: group)
            delay(0.001)
            post(.leftMouseUp, window, at: away, local: away, button: button, number: 2, state: 1, subtype: 3, flags: flags, group: group)
            delay(0.1)
        }
        let clicks = chromium ? min(max(count, 1), 2) : max(count, 1)
        for state in 1...clicks {
            AgentCursor.shared.pulse()
            post(down, window, at: point, button: button, number: 3, state: Int64(state), subtype: subtype, flags: flags, group: group)
            delay(left ? 0.001 : 0.028)
            post(up, window, at: point, button: button, number: 3, state: Int64(state), subtype: subtype, flags: flags, group: group)
            if state < clicks { delay(0.08) }
        }
        press(modifiers: modifiers, isDown: false, pid: window.pid, window: window.id)
        delay(0.15)
    }

    static func drag(_ window: WindowRef, from start: CGPoint, to end: CGPoint, modifiers: [KeyCombo.Modifier]) {
        let chromium = AppKind.isChromium(window.pid)
        let flags = KeyCombo(keyCode: nil, modifiers: modifiers).flags
        let group = clickGroup()
        showPointer(window, at: start)
        prepare(window)
        press(modifiers: modifiers, isDown: true, pid: window.pid, window: window.id)
        post(.mouseMoved, window, at: start, button: .left, number: 2, state: 0, subtype: 0, flags: flags, group: group)
        delay(0.015)
        if chromium {
            let away = CGPoint(x: -1, y: -1)
            post(.leftMouseDown, window, at: away, local: away, button: .left, number: 1, state: 1, subtype: 3, flags: flags, group: group)
            delay(0.001)
            post(.leftMouseUp, window, at: away, local: away, button: .left, number: 2, state: 1, subtype: 3, flags: flags, group: group)
            delay(0.1)
        }
        post(.leftMouseDown, window, at: start, button: .left, number: 3, state: 1, subtype: 0, flags: flags, group: group)
        delay(0.03)
        let steps = 16
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let point = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            if isVisible(window, at: point) { AgentCursor.shared.follow(point) }
            post(.leftMouseDragged, window, at: point, button: .left, number: 3, state: 1, subtype: 0, flags: flags, group: group)
            delay(step == steps ? 0.05 : 0.015)
        }
        post(.leftMouseUp, window, at: end, button: .left, number: 3, state: 1, subtype: 0, flags: flags, group: group)
        press(modifiers: modifiers, isDown: false, pid: window.pid, window: window.id)
        delay(0.15)
    }

    /// Wheel notches at a point. Positive `dy` scrolls content down, as in Input.scroll.
    static func scroll(_ window: WindowRef, at point: CGPoint, dx: Int, dy: Int) {
        showPointer(window, at: point)
        post(.mouseMoved, window, at: point, button: .left, number: 2, state: 0, subtype: 0, flags: [], group: clickGroup())
        delay(0.012)
        let notches = max(abs(dx), abs(dy))
        for index in 0..<notches {
            let vertical = index < abs(dy) ? Int32(-dy.signum() * 3) : 0
            let horizontal = index < abs(dx) ? Int32(-dx.signum() * 3) : 0
            guard let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: vertical,
                                      wheel2: horizontal, wheel3: 0) else { continue }
            event.location = point
            stamp(event, window)
            SkyLight.setWindowLocation(event, window.local(point))
            SkyLight.post(event, to: window.pid)
            delay(0.012)
        }
        delay(0.2)
    }

    // MARK: Keys

    /// Types text into the app's focused element. Newlines and tabs press Return and Tab.
    static func type(_ text: String, pid: pid_t, window: WindowRef?) throws {
        if let window { prepare(window) }
        let chromium = AppKind.isChromium(pid)
        let start = Turns.now
        var typed = 0
        var pending: [UniChar] = []
        func flush() {
            guard !pending.isEmpty else { return }
            for chunkStart in stride(from: 0, to: pending.count, by: 16) {
                let chunk = Array(pending[chunkStart..<min(chunkStart + 16, pending.count)])
                for isDown in [true, false] {
                    key(0, down: isDown, flags: [], unicode: chunk, pid: pid, window: window?.id)
                }
                delay(0.008)
            }
            pending = []
        }
        for character in text {
            // The person took over the app: stop rather than type into what they're doing.
            if pid == frontmostPID(), Turns.shared.personActed(since: start) {
                flush()
                throw ToolError("Stopped after \(typed) of \(text.count) characters: the person started using the mouse or "
                    + "keyboard in this app. Look again before carrying on.")
            }
            typed += 1
            switch character {
            case "\n", "\r\n", "\r":
                flush()
                tap(CGKeyCode(kVK_Return), flags: [], pid: pid, window: window?.id)
            case "\t":
                flush()
                tap(CGKeyCode(kVK_Tab), flags: [], pid: pid, window: window?.id)
            default:
                // Chromium drops key events that carry only text; give it the key the character is on.
                if chromium, let (code, shift) = KeyCombo.usKey(for: character) {
                    flush()
                    let units = Array(String(character).utf16)
                    let flags: CGEventFlags = shift ? .maskShift : []
                    key(code, down: true, flags: flags, unicode: units, pid: pid, window: window?.id)
                    key(code, down: false, flags: flags, unicode: units, pid: pid, window: window?.id)
                    delay(0.004)
                } else {
                    pending.append(contentsOf: String(character).utf16)
                }
            }
        }
        flush()
        delay(0.1)
    }

    static func press(_ combo: KeyCombo, times: Int, pid: pid_t, window: WindowRef?) {
        if let window { prepare(window) }
        press(modifiers: combo.modifiers, isDown: true, pid: pid, window: window?.id)
        for _ in 0..<max(1, times) {
            if let code = combo.keyCode {
                key(code, down: true, flags: combo.flags, unicode: nil, pid: pid, window: window?.id)
                delay(0.008)
                // A key-up that still carries Command makes some background apps repeat the shortcut.
                key(code, down: false, flags: combo.flags.subtracting(.maskCommand), unicode: nil, pid: pid, window: window?.id)
            }
            delay(0.03)
        }
        press(modifiers: combo.modifiers, isDown: false, pid: pid, window: window?.id)
        delay(0.12)
    }

    /// Inserts text at the insertion point of a text element through accessibility, and checks it arrived. Works
    /// whether or not the app is in front.
    static func insert(_ text: String, into element: AXUIElement) -> Bool {
        guard !text.contains("\n") else { return false }
        let before = AXUI.value(element, kAXValueAttribute) as? String
        _ = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success else {
            return false
        }
        let tail = String(text.suffix(24))
        for _ in 0..<10 {
            delay(0.02)
            if let now = AXUI.value(element, kAXValueAttribute) as? String, now != before, now.contains(tail) { return true }
        }
        return false
    }

    // MARK: Focus

    /// Tells a window it has focus without raising it, as before a menu shortcut chosen through accessibility.
    static func focus(_ window: WindowRef) { prepare(window) }

    /// Readies a window that isn't in front for input, without raising it or touching the person's app.
    private static func prepare(_ window: WindowRef) {
        guard frontmostPID() != window.pid else { return }
        if SkyLight.focusWithoutRaise(pid: window.pid, window: window.id) { delay(0.05) }
    }

    /// Runs a background action, then puts the person's app back in front if the target brought itself forward
    /// (some apps do on a click), unless the person switched apps themselves meanwhile.
    static func guarded<T>(target: pid_t, _ body: () throws -> T) rethrows -> T {
        let prior = frontmostPID()
        let start = Turns.now
        defer {
            if let prior, prior != target {
                delay(0.05)
                if frontmostPID() == target, !Turns.shared.personActed(since: start),
                   let app = NSRunningApplication(processIdentifier: prior) {
                    Apps.bringForward(app)
                }
            }
        }
        return try body()
    }

    static func frontmostPID() -> pid_t? {
        onMain { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    }

    // MARK: Events

    private static func types(for button: CGMouseButton) -> (CGEventType, CGEventType) {
        switch button {
        case .right: return (.rightMouseDown, .rightMouseUp)
        case .center: return (.otherMouseDown, .otherMouseUp)
        default: return (.leftMouseDown, .leftMouseUp)
        }
    }

    /// Events made as if by the hardware, as Cua Driver makes them.
    private static let source = CGEventSource(stateID: .hidSystemState)

    private static func clickGroup() -> Int64 { Int64(DispatchTime.now().uptimeNanoseconds % 1_000_000_000) }

    private static func post(_ type: CGEventType, _ window: WindowRef, at point: CGPoint, local: CGPoint? = nil,
                             button: CGMouseButton, number: Int64, state: Int64, subtype: Int64, flags: CGEventFlags, group: Int64) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
        event.flags = flags
        event.setIntegerValueField(.mouseEventNumber, value: number)
        event.setIntegerValueField(.mouseEventClickState, value: state)
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button.rawValue))
        event.setIntegerValueField(.mouseEventSubtype, value: subtype)
        let isDown = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged].contains(type)
        event.setDoubleValueField(.mouseEventPressure, value: isDown ? 1 : 0)
        stamp(event, window)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.id))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.id))
        if let field = CGEventField(rawValue: 58) { event.setIntegerValueField(field, value: group) }
        SkyLight.setWindowLocation(event, local ?? window.local(point))
        SkyLight.post(event, to: window.pid)
    }

    /// Fields every background event carries: Baymac's tag, the target process and the target window.
    private static func stamp(_ event: CGEvent, _ window: WindowRef) {
        event.setIntegerValueField(.eventSourceUserData, value: Turns.eventTag)
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(window.pid))
        if let field = CGEventField(rawValue: 51) { event.setIntegerValueField(field, value: Int64(window.id)) }
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.id))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.id))
    }

    private static func key(_ code: CGKeyCode, down: Bool, flags: CGEventFlags, unicode: [UniChar]?, pid: pid_t, window: CGWindowID?) {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return }
        event.flags = flags
        if let unicode { event.keyboardSetUnicodeString(stringLength: unicode.count, unicodeString: unicode) }
        event.setIntegerValueField(.eventSourceUserData, value: Turns.eventTag)
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
        if let window, let field = CGEventField(rawValue: 51) { event.setIntegerValueField(field, value: Int64(window)) }
        SkyLight.post(event, to: pid)
    }

    private static func tap(_ code: CGKeyCode, flags: CGEventFlags, pid: pid_t, window: CGWindowID?) {
        key(code, down: true, flags: flags, unicode: nil, pid: pid, window: window)
        delay(0.008)
        key(code, down: false, flags: flags, unicode: nil, pid: pid, window: window)
        delay(0.01)
    }

    private static func press(modifiers: [KeyCombo.Modifier], isDown: Bool, pid: pid_t, window: CGWindowID?) {
        var flags = CGEventFlags()
        for modifier in isDown ? modifiers : modifiers.reversed() {
            if isDown { flags.insert(modifier.flag) }
            key(modifier.keyCode, down: isDown, flags: isDown ? flags : [], unicode: nil, pid: pid, window: window)
            delay(0.008)
        }
    }

    // MARK: The Baymac pointer

    /// Shows the agent's pointer only where the person can see the target window, so it never seems to click in
    /// a window that covers it.
    private static func showPointer(_ window: WindowRef, at point: CGPoint) {
        if isVisible(window, at: point) { AgentCursor.shared.moveTo(point) }
    }

    static func isVisible(_ window: WindowRef, at point: CGPoint) -> Bool {
        Windows.topmost(at: point)?.id == window.id
    }
}

extension KeyCombo {
    /// The US-layout key and whether Shift is needed, for a printable ASCII character.
    static func usKey(for character: Character) -> (CGKeyCode, Bool)? {
        guard let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1, scalar.isASCII else { return nil }
        let text = String(character)
        if let (code, shift) = usKeys[text] { return (code, shift) }
        let lower = text.lowercased()
        if lower != text, let (code, _) = usKeys[lower] { return (code, true) }
        return nil
    }

    /// The character on a US-layout key, unshifted, as menus show shortcuts.
    static func usCharacter(for code: CGKeyCode) -> String? {
        usKeys.first { $0.value.0 == code && !$0.value.1 }?.key
    }

    private static let usKeys: [String: (CGKeyCode, Bool)] = {
        var keys: [String: (Int, Bool)] = [
            "a": (kVK_ANSI_A, false), "b": (kVK_ANSI_B, false), "c": (kVK_ANSI_C, false), "d": (kVK_ANSI_D, false),
            "e": (kVK_ANSI_E, false), "f": (kVK_ANSI_F, false), "g": (kVK_ANSI_G, false), "h": (kVK_ANSI_H, false),
            "i": (kVK_ANSI_I, false), "j": (kVK_ANSI_J, false), "k": (kVK_ANSI_K, false), "l": (kVK_ANSI_L, false),
            "m": (kVK_ANSI_M, false), "n": (kVK_ANSI_N, false), "o": (kVK_ANSI_O, false), "p": (kVK_ANSI_P, false),
            "q": (kVK_ANSI_Q, false), "r": (kVK_ANSI_R, false), "s": (kVK_ANSI_S, false), "t": (kVK_ANSI_T, false),
            "u": (kVK_ANSI_U, false), "v": (kVK_ANSI_V, false), "w": (kVK_ANSI_W, false), "x": (kVK_ANSI_X, false),
            "y": (kVK_ANSI_Y, false), "z": (kVK_ANSI_Z, false),
            "1": (kVK_ANSI_1, false), "2": (kVK_ANSI_2, false), "3": (kVK_ANSI_3, false), "4": (kVK_ANSI_4, false),
            "5": (kVK_ANSI_5, false), "6": (kVK_ANSI_6, false), "7": (kVK_ANSI_7, false), "8": (kVK_ANSI_8, false),
            "9": (kVK_ANSI_9, false), "0": (kVK_ANSI_0, false),
            "!": (kVK_ANSI_1, true), "@": (kVK_ANSI_2, true), "#": (kVK_ANSI_3, true), "$": (kVK_ANSI_4, true),
            "%": (kVK_ANSI_5, true), "^": (kVK_ANSI_6, true), "&": (kVK_ANSI_7, true), "*": (kVK_ANSI_8, true),
            "(": (kVK_ANSI_9, true), ")": (kVK_ANSI_0, true),
            " ": (kVK_Space, false), "-": (kVK_ANSI_Minus, false), "_": (kVK_ANSI_Minus, true),
            "=": (kVK_ANSI_Equal, false), "+": (kVK_ANSI_Equal, true), "[": (kVK_ANSI_LeftBracket, false),
            "{": (kVK_ANSI_LeftBracket, true), "]": (kVK_ANSI_RightBracket, false), "}": (kVK_ANSI_RightBracket, true),
            "\\": (kVK_ANSI_Backslash, false), "|": (kVK_ANSI_Backslash, true), ";": (kVK_ANSI_Semicolon, false),
            ":": (kVK_ANSI_Semicolon, true), "'": (kVK_ANSI_Quote, false), "\"": (kVK_ANSI_Quote, true),
            ",": (kVK_ANSI_Comma, false), "<": (kVK_ANSI_Comma, true), ".": (kVK_ANSI_Period, false),
            ">": (kVK_ANSI_Period, true), "/": (kVK_ANSI_Slash, false), "?": (kVK_ANSI_Slash, true),
            "`": (kVK_ANSI_Grave, false), "~": (kVK_ANSI_Grave, true),
        ]
        return keys.mapValues { (CGKeyCode($0.0), $0.1) }
    }()
}
