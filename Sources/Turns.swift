import AppKit

/// Who a request came from: one agent's session, or one client when it keeps no session.
struct Caller {
    let key: String
    let name: String

    static let local = Caller(key: "local", name: "Baymac")
}

/// A call can't act yet: the person is using the Mac, or another agent has the app or the pointer.
/// Nothing was done, so the call can run again once it's its turn.
struct TurnBlocked: Error {
    enum Reason { case person, agent }
    let reason: Reason
    let message: String
}

/// Taking turns. The person always goes first: an agent that needs the shared pointer and keyboard, or wants
/// the app the person is working in, waits until they've been still for a moment. Agents take turns with each
/// other one app at a time, and one at a time for the shared pointer and keyboard. Agents working in the
/// background in different apps don't wait for anyone.
final class Turns {
    static let shared = Turns()

    /// Marks the events Baymac makes (in eventSourceUserData), so they don't count as the person's.
    static let eventTag: Int64 = 0x4261_796D_6163
    /// How long the person has to be still before an agent goes ahead.
    static let quietPeriod: TimeInterval = 1.5
    /// How long a call waits for its turn before it gives up and says why.
    static let patience: TimeInterval = 20
    /// How long an agent keeps an app, or the pointer, after its last action.
    static let holdTime: TimeInterval = 12

    enum Resource: Hashable {
        /// The one mouse pointer and keyboard focus the person also uses.
        case pointer
        case app(pid_t)
    }

    private struct Hold {
        let caller: Caller
        var until: TimeInterval
        let since: TimeInterval
    }

    private let lock = NSLock()
    private var lastPersonInput: TimeInterval = 0
    /// Recent pointer moves: a single twitch of the trackpad isn't someone using the Mac.
    private var recentMoves: [TimeInterval] = []
    private var lastFlags: UInt64 = 0
    private var holds: [Resource: Hold] = [:]
    private var tap: CFMachPort?
    private var tapRunLoop: CFRunLoop?

    private init() {}

    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: The person

    /// Watches the mouse, trackpad and keyboard. Needs Accessibility; call again once it's granted.
    func startWatching() {
        lock.lock()
        let running = tap != nil
        lock.unlock()
        guard !running, AXIsProcessTrusted() else { return }

        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self else { ready.signal(); return }
            let types: [CGEventType] = [
                .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
                .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel,
                .keyDown, .keyUp, .flagsChanged,
            ]
            var mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
            mask |= CGEventMask(1) << 29   // trackpad gestures
            // An active tap needs only Accessibility; a listen-only one would ask for Input Monitoring. It
            // passes every event through untouched.
            guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                              eventsOfInterest: mask, callback: personInputCallback,
                                              userInfo: Unmanaged.passUnretained(self).toOpaque()),
                  let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
                ready.signal()
                return
            }
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            self.lock.lock()
            self.tap = tap
            self.tapRunLoop = CFRunLoopGetCurrent()
            self.lock.unlock()
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "baymac.turns"
        thread.qualityOfService = .userInteractive
        thread.start()
        _ = ready.wait(timeout: .now() + 2)
    }

    var isWatching: Bool {
        lock.lock()
        defer { lock.unlock() }
        return tap != nil
    }

    /// An event from the mouse, trackpad or keyboard. Baymac's own events carry its tag and don't count.
    fileprivate func observe(_ type: CGEventType, _ event: CGEvent) {
        guard event.getIntegerValueField(.eventSourceUserData) != Self.eventTag else { return }
        let now = Self.now
        lock.lock()
        defer { lock.unlock() }
        switch type {
        case .mouseMoved:
            // As Freefall does: three moves within a quarter second, not one stray nudge.
            recentMoves = recentMoves.filter { now - $0 <= 0.25 } + [now]
            guard recentMoves.count >= 3 else { return }
        case .flagsChanged:
            // Keyboard remappers repeat modifier events unchanged; only a change is the person.
            let flags = event.flags.rawValue
            defer { lastFlags = flags }
            guard flags != lastFlags else { return }
        default:
            break
        }
        lastPersonInput = now
    }

    fileprivate func reenableTap() {
        lock.lock()
        let tap = self.tap
        lock.unlock()
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
    }

    /// Seconds since the person last touched the mouse, trackpad or keyboard.
    var secondsSincePersonInput: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return Self.now - lastPersonInput
    }

    var personIsActive: Bool { secondsSincePersonInput < Self.quietPeriod }

    /// Whether the person has touched the mouse, trackpad or keyboard since `time` (an uptime).
    func personActed(since time: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return lastPersonInput >= time
    }

    // MARK: Agents

    /// Takes `resources` for `caller`, or throws when it isn't their turn. Call it after working out what the
    /// action needs and before doing anything, so a blocked call can simply run again.
    func claim(_ resources: Set<Resource>, for caller: Caller, waitForPerson: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        let now = Self.now
        if waitForPerson, now - lastPersonInput < Self.quietPeriod {
            throw TurnBlocked(reason: .person, message: "The person is using the Mac right now (they moved the mouse or typed a "
                + "moment ago), and this needs \(resources.contains(.pointer) ? "the pointer and keyboard they're using" : "the app they're working in").")
        }
        for resource in resources {
            guard let hold = holds[resource], hold.caller.key != caller.key, hold.until > now else { continue }
            let seconds = Int(now - hold.since)
            throw TurnBlocked(reason: .agent, message: "Another agent, \(hold.caller.name), is using \(Self.describe(resource))"
                + (seconds >= 2 ? " (for the last \(seconds) seconds)" : "") + ".")
        }
        for resource in resources {
            let previous = holds[resource]
            let since = previous.flatMap { $0.caller.key == caller.key && $0.until > now ? $0.since : nil } ?? now
            holds[resource] = Hold(caller: caller, until: now + Self.holdTime, since: since)
        }
    }

    /// Restarts the hold time on everything `caller` holds, after an action finishes.
    func touch(_ caller: Caller) {
        lock.lock()
        defer { lock.unlock() }
        let until = Self.now + Self.holdTime
        for (resource, hold) in holds where hold.caller.key == caller.key {
            holds[resource]?.until = max(hold.until, until)
        }
    }

    /// Lets go of everything `caller` holds, when its session ends.
    func release(_ caller: Caller) {
        lock.lock()
        holds = holds.filter { $0.value.caller.key != caller.key }
        lock.unlock()
    }

    func releaseAll() {
        lock.lock()
        holds.removeAll()
        lock.unlock()
    }

    /// Who holds what now, for the menu.
    func current() -> [(Caller, String)] {
        lock.lock()
        defer { lock.unlock() }
        let now = Self.now
        return holds.filter { $0.value.until > now }.map { ($0.value.caller, Self.describe($0.key)) }
    }

    private static func describe(_ resource: Resource) -> String {
        switch resource {
        case .pointer: return "the pointer and keyboard"
        case let .app(pid):
            let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)"
            return name
        }
    }
}

private let personInputCallback: CGEventTapCallBack = { _, type, event, info in
    guard let info else { return Unmanaged.passUnretained(event) }
    let turns = Unmanaged<Turns>.fromOpaque(info).takeUnretainedValue()
    switch type {
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        turns.reenableTap()
    default:
        turns.observe(type, event)
    }
    return Unmanaged.passUnretained(event)
}

extension Caller {
    private final class Box {
        let caller: Caller
        init(_ caller: Caller) { self.caller = caller }
    }

    private static let threadKey = "baymac.caller"

    /// The agent whose tool call this thread is running, for state kept per agent such as its screenshot's mapping.
    static var current: Caller {
        (Thread.current.threadDictionary[threadKey] as? Box)?.caller ?? .local
    }

    /// Runs `body` as `caller`'s call.
    static func acting<T>(as caller: Caller, _ body: () throws -> T) rethrows -> T {
        let dictionary = Thread.current.threadDictionary
        let previous = dictionary[threadKey]
        dictionary[threadKey] = Box(caller)
        defer { dictionary[threadKey] = previous }
        return try body()
    }
}
