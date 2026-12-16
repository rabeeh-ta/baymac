import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// A key press with modifiers, parsed from text like "cmd+shift+a", "return" or "ctrl+left".
struct KeyCombo: Equatable {
    /// nil when the combination is only modifiers ("shift"), as for a modified click.
    let keyCode: CGKeyCode?
    let modifiers: [Modifier]

    enum Modifier: String, CaseIterable {
        case command, control, option, shift, function

        var flag: CGEventFlags {
            switch self {
            case .command: return .maskCommand
            case .control: return .maskControl
            case .option: return .maskAlternate
            case .shift: return .maskShift
            case .function: return .maskSecondaryFn
            }
        }

        var keyCode: CGKeyCode {
            switch self {
            case .command: return CGKeyCode(kVK_Command)
            case .control: return CGKeyCode(kVK_Control)
            case .option: return CGKeyCode(kVK_Option)
            case .shift: return CGKeyCode(kVK_Shift)
            case .function: return CGKeyCode(kVK_Function)
            }
        }

        init?(name: String) {
            switch name {
            case "cmd", "command", "super", "meta", "win", "⌘": self = .command
            case "ctrl", "control", "⌃": self = .control
            case "alt", "option", "opt", "⌥": self = .option
            case "shift", "⇧": self = .shift
            case "fn", "function", "globe": self = .function
            default: return nil
            }
        }
    }

    var flags: CGEventFlags { modifiers.reduce(into: CGEventFlags()) { $0.insert($1.flag) } }

    /// nil when a part isn't a known key or modifier, or there is more than one key.
    static func parse(_ text: String) -> KeyCombo? {
        var parts = text.lowercased().split(separator: "+", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        // "cmd++" means command and the plus key.
        if parts.count >= 2, parts.suffix(2).allSatisfy(\.isEmpty) { parts = parts.dropLast(2) + ["plus"] }
        guard !parts.isEmpty, !parts.contains(where: \.isEmpty) else { return nil }

        var modifiers: [Modifier] = []
        var keyCode: CGKeyCode?
        for part in parts {
            if let modifier = Modifier(name: part) {
                if !modifiers.contains(modifier) { modifiers.append(modifier) }
            } else if let code = keyCodes[part], keyCode == nil {
                keyCode = code
            } else if part == "plus", keyCode == nil {
                keyCode = CGKeyCode(kVK_ANSI_Equal)
                if !modifiers.contains(.shift) { modifiers.append(.shift) }
            } else {
                return nil
            }
        }
        return KeyCombo(keyCode: keyCode, modifiers: modifiers)
    }

    /// Key names to virtual key codes (US ANSI positions for the printable keys).
    private static let keyCodes: [String: CGKeyCode] = {
        var codes: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
            "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
            "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4, "5": kVK_ANSI_5,
            "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space, "escape": kVK_Escape,
            "esc": kVK_Escape, "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
            "del": kVK_ForwardDelete, "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow,
            "right": kVK_RightArrow, "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "page_up": kVK_PageUp,
            "pagedown": kVK_PageDown, "page_down": kVK_PageDown,
            "minus": kVK_ANSI_Minus, "-": kVK_ANSI_Minus, "equal": kVK_ANSI_Equal, "=": kVK_ANSI_Equal,
            "comma": kVK_ANSI_Comma, ",": kVK_ANSI_Comma, "period": kVK_ANSI_Period, ".": kVK_ANSI_Period,
            "slash": kVK_ANSI_Slash, "/": kVK_ANSI_Slash, "backslash": kVK_ANSI_Backslash, "\\": kVK_ANSI_Backslash,
            "semicolon": kVK_ANSI_Semicolon, ";": kVK_ANSI_Semicolon, "quote": kVK_ANSI_Quote, "'": kVK_ANSI_Quote,
            "grave": kVK_ANSI_Grave, "`": kVK_ANSI_Grave, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
            "volumeup": kVK_VolumeUp, "volumedown": kVK_VolumeDown, "mute": kVK_Mute, "help": kVK_Help,
        ]
        let functionKeys = [
            kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
            kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
        ]
        for (index, code) in functionKeys.enumerated() { codes["f\(index + 1)"] = code }
        return codes.mapValues { CGKeyCode($0) }
    }()
}

/// Synthesized pointer and keyboard events, posted the way the hardware would send them.
enum Input {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requireTrusted() throws {
        guard isTrusted else {
            throw ToolError("Baymac can't use the Mac yet: it needs Accessibility permission. Ask the user to turn on "
                + "Baymac in System Settings › Privacy & Security › Accessibility.")
        }
    }

    /// Where the pointer is, in global points.
    static var cursor: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    static func move(to point: CGPoint, dragging: Bool = false) {
        AgentCursor.shared.moveTo(point)
        post(dragging ? .leftMouseDragged : .mouseMoved, at: point)
    }

    static func click(at point: CGPoint, button: CGMouseButton, count: Int, modifiers: [KeyCombo.Modifier]) {
        let home = PointerHome()
        defer { home.restore() }
        let (down, up): (CGEventType, CGEventType)
        switch button {
        case .right: (down, up) = (.rightMouseDown, .rightMouseUp)
        case .center: (down, up) = (.otherMouseDown, .otherMouseUp)
        default: (down, up) = (.leftMouseDown, .leftMouseUp)
        }
        let flags = modifiers.reduce(into: CGEventFlags()) { $0.insert($1.flag) }
        AgentCursor.shared.moveTo(point)
        post(.mouseMoved, at: point)
        delay(0.04)
        press(modifiers: modifiers, isDown: true)
        for state in 1...max(1, count) {
            AgentCursor.shared.pulse()
            post(down, at: point, button: button, clickState: state, flags: flags)
            delay(0.02)
            post(up, at: point, button: button, clickState: state, flags: flags)
            delay(0.05)
        }
        press(modifiers: modifiers, isDown: false)
        delay(0.15)
    }

    static func drag(from start: CGPoint, to end: CGPoint, modifiers: [KeyCombo.Modifier] = []) {
        let home = PointerHome()
        defer { home.restore() }
        let flags = modifiers.reduce(into: CGEventFlags()) { $0.insert($1.flag) }
        AgentCursor.shared.moveTo(start)
        post(.mouseMoved, at: start)
        delay(0.05)
        press(modifiers: modifiers, isDown: true)
        post(.leftMouseDown, at: start, flags: flags)
        delay(0.1)
        let steps = 16
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let point = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            AgentCursor.shared.follow(point)
            post(.leftMouseDragged, at: point, flags: flags)
            delay(0.015)
        }
        delay(0.1)
        post(.leftMouseUp, at: end, flags: flags)
        press(modifiers: modifiers, isDown: false)
        delay(0.15)
    }

    /// Wheel notches at a point. Positive `dy` scrolls content down (as dragging a scrollbar down).
    static func scroll(at point: CGPoint, dx: Int, dy: Int) {
        let home = PointerHome()
        defer { home.restore() }
        AgentCursor.shared.moveTo(point)
        post(.mouseMoved, at: point)
        delay(0.04)
        let notches = max(abs(dx), abs(dy))
        for index in 0..<notches {
            let vertical = index < abs(dy) ? Int32(-dy.signum() * 3) : 0
            let horizontal = index < abs(dx) ? Int32(-dx.signum() * 3) : 0
            let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: vertical,
                                wheel2: horizontal, wheel3: 0)
            event?.setIntegerValueField(.eventSourceUserData, value: Turns.eventTag)
            event?.post(tap: .cghidEventTap)
            delay(0.012)
        }
        delay(0.2)
    }

    /// Types into whatever has keyboard focus. Stops, and throws, if the person starts typing or clicking.
    static func type(_ text: String) throws {
        let start = Turns.now
        var typed = 0
        var pending = ""
        func flush() {
            guard !pending.isEmpty else { return }
            let units = Array(pending.utf16)
            // An event carries a short string; longer text goes out in pieces.
            for start in stride(from: 0, to: units.count, by: 16) {
                let chunk = Array(units[start..<min(start + 16, units.count)])
                for isDown in [true, false] {
                    let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: isDown)
                    event?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                    event?.setIntegerValueField(.eventSourceUserData, value: Turns.eventTag)
                    event?.post(tap: .cghidEventTap)
                }
                delay(0.008)
            }
            pending = ""
        }
        for character in text {
            if Turns.shared.personActed(since: start) {
                flush()
                throw ToolError("Stopped after \(typed) of \(text.count) characters: the person started using the mouse or keyboard. "
                    + "Look again before carrying on, or work in the background by passing app.")
            }
            typed += 1
            switch character {
            case "\n", "\r\n", "\r":
                flush()
                tap(CGKeyCode(kVK_Return), flags: [])
                delay(0.01)
            case "\t":
                flush()
                tap(CGKeyCode(kVK_Tab), flags: [])
                delay(0.01)
            default:
                pending.append(character)
            }
        }
        flush()
        delay(0.1)
    }

    static func press(_ combo: KeyCombo, times: Int) {
        press(modifiers: combo.modifiers, isDown: true)
        for _ in 0..<max(1, times) {
            if let keyCode = combo.keyCode { tap(keyCode, flags: combo.flags) }
            delay(0.03)
        }
        press(modifiers: combo.modifiers, isDown: false)
        delay(0.12)
    }

    static func hold(_ combo: KeyCombo, seconds: Double) {
        press(modifiers: combo.modifiers, isDown: true)
        if let keyCode = combo.keyCode { postKey(keyCode, isDown: true, flags: combo.flags) }
        delay(seconds)
        if let keyCode = combo.keyCode { postKey(keyCode, isDown: false, flags: combo.flags) }
        press(modifiers: combo.modifiers, isDown: false)
    }

    // MARK: Events

    /// Modifier keys go down and up as real key events, so system shortcuts see them too.
    private static func press(modifiers: [KeyCombo.Modifier], isDown: Bool) {
        var flags = CGEventFlags()
        for modifier in isDown ? modifiers : modifiers.reversed() {
            if isDown { flags.insert(modifier.flag) }
            postKey(modifier.keyCode, isDown: isDown, flags: isDown ? flags : [])
            delay(0.01)
        }
    }

    private static func tap(_ keyCode: CGKeyCode, flags: CGEventFlags) {
        postKey(keyCode, isDown: true, flags: flags)
        postKey(keyCode, isDown: false, flags: flags)
    }

    private static func postKey(_ keyCode: CGKeyCode, isDown: Bool, flags: CGEventFlags) {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: isDown)
        event?.flags = flags
        event?.setIntegerValueField(.eventSourceUserData, value: Turns.eventTag)
        event?.post(tap: .cghidEventTap)
    }

    private static func post(_ type: CGEventType, at point: CGPoint, button: CGMouseButton = .left,
                             clickState: Int = 1, flags: CGEventFlags = []) {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point,
                                  mouseButton: button) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        event.setIntegerValueField(.eventSourceUserData, value: Turns.eventTag)
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }
}

/// Where the person's pointer was before an agent borrowed it, to put it back afterwards, unless the person
/// moved it meanwhile.
private struct PointerHome {
    let point = Input.cursor
    let since = Turns.now

    func restore() {
        guard Settings.shared.returnPointer, !Turns.shared.personActed(since: since) else { return }
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(1)
    }
}
