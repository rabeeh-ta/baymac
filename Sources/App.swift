import AppKit

/// The menu bar app: turns the MCP server and tunnel on and off, shows who's connected, and opens
/// Settings and the setup guide.
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let settings = Settings.shared
    let tunnel = Tunnel.shared
    let tools = ToolRegistry()
    private(set) lazy var mcp = MCPServer(tools: tools)
    private lazy var http = HTTPServer { [weak self] request, respond in
        guard let self else { return respond(HTTPResponse(status: 503)) }
        self.mcp.handle(request, respond: respond)
    }

    private lazy var status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private var menuTimer: Timer?
    private var shownClientKeys: [String] = []
    private var shownActivityDate: Date?
    private var shownSummary = ""
    private var flashTimer: Timer?
    private var busyCount = 0
    /// When the last tool call finished. The green dot shows while tools run and stays on through the
    /// pauses between an agent's steps; it goes off once the agent has been quiet for a while.
    private var lastUse = Date.distantPast
    private var inUseTimer: Timer?
    private static let inUseLinger: TimeInterval = 15
    private lazy var inUseDot: NSView = {
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        dot.layer?.cornerRadius = 4.5
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.isHidden = true
        return dot
    }()

    private(set) var serverState: HTTPServer.State = .stopped
    private(set) var activity: [Activity] = []
    private var settingsWindow: SettingsWindow?
    private var onboarding: Onboarding?

    private let releaseUpdates = ReleaseUpdates()
    private var updateTimer: Timer?
    private(set) lazy var updateStatus: UpdateStatus = releaseUpdates == nil ? .unavailable : .notChecked

    /// Posted when anything Settings or the guide shows has changed.
    static let changedNotification = Notification.Name("BaymacChanged")

    var isOn: Bool { settings.serverOn }

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard SelfInstall.isRunningFromDiskImage else { return start() }
        // Opened from the disk image: install into Applications and hand over to that copy.
        SelfInstall.install { installed in
            if installed { return NSApp.terminate(nil) }
            self.start()
            let alert = NSAlert()
            alert.messageText = "Couldn’t install Baymac"
            alert.informativeText = "Drag Baymac into your Applications folder, then open it from there."
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    private func start() {
        status.isVisible = true
        status.button?.toolTip = "Baymac"
        menu.delegate = self
        menu.autoenablesItems = false
        status.menu = menu
        updateIcon()

        tunnel.cleanUpStale()
        http.onState = { [weak self] state in
            self?.serverState = state
            self?.changed()
        }
        tunnel.onState = { [weak self] _ in self?.changed() }
        mcp.onActivity = { [weak self] entry in
            guard let self else { return }
            self.activity.insert(entry, at: 0)
            if self.activity.count > 30 { self.activity.removeLast() }
            self.changed()
        }
        mcp.onBusy = { [weak self] busy in
            guard let self else { return }
            self.busyCount = max(0, self.busyCount + (busy ? 1 : -1))
            if !busy {
                self.lastUse = Date()
                self.inUseTimer?.invalidate()
                self.inUseTimer = Timer.scheduledTimer(withTimeInterval: Self.inUseLinger + 0.1, repeats: false) { [weak self] _ in
                    self?.updateIcon()
                }
            }
            self.updateIcon()
        }

        if settings.serverOn { startServer() }
        watchForThePerson()

        if releaseUpdates != nil {
            checkForUpdates()
            updateTimer = Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in
                self?.checkForUpdates()
            }
        }

        let volume = SelfInstall.volumeToEject
        if let volume { SelfInstall.eject(volume) }
        if Permissions.screenRecording { Permissions.forgetScreenRequest() }
        if let page = UserDefaults.standard.object(forKey: Self.resumeGuideKey) as? Int {
            UserDefaults.standard.removeObject(forKey: Self.resumeGuideKey)
            showOnboarding(page: page)
        } else if !settings.hasLaunched || volume != nil && !Permissions.allGranted {
            settings.hasLaunched = true
            showOnboarding()
        }
    }

    /// Notices the person's own mouse and keyboard, so agents wait their turn. That needs Accessibility, so until it's
    /// granted, try again every few seconds.
    private func watchForThePerson() {
        Turns.shared.startWatching()
        guard !Turns.shared.isWatching else { return }
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { timer in
            Turns.shared.startWatching()
            if Turns.shared.isWatching { timer.invalidate() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // System Settings quits Baymac when Screen Recording is switched on, and doesn't always
        // open it again. Come back by ourselves, with the guide where it was.
        if !quitting, Permissions.awaitingScreenRestart { prepareReopen() }
        tunnel.stop()
        http.stop()
    }

    /// Set when the person quits from the menu, so only other quits reopen Baymac.
    private var quitting = false
    private static let resumeGuideKey = "resumeGuidePage"

    /// Quits and opens Baymac again: macOS hands new permissions only to a fresh launch.
    @objc func reopen() {
        prepareReopen()
        quitting = true
        NSApp.terminate(nil)
    }

    private func prepareReopen() {
        if let onboarding, onboarding.window.isVisible {
            UserDefaults.standard.set(onboarding.currentPage, forKey: Self.resumeGuideKey)
        }
        // A helper waits for this process to end, then opens the app again.
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$2\"",
                            "reopen", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath]
        try? helper.run()
    }

    // MARK: Server

    func startServer() {
        settings.serverOn = true
        http.start(port: settings.port, localOnly: !settings.allowNetwork)
        if settings.tunnelOn { tunnel.start(port: settings.port) }
        changed()
    }

    func stopServer() {
        settings.serverOn = false
        tools.cancelRunning()
        tunnel.stop()
        http.stop()
        mcp.forgetClients()
        changed()
    }

    /// Applies a new port or network setting by restarting what's running.
    func restartServer() {
        guard settings.serverOn else { return changed() }
        tunnel.stop()
        http.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.startServer() }
    }

    func startTunnel() {
        settings.tunnelOn = true
        if !settings.serverOn {
            startServer()
        } else {
            tunnel.start(port: settings.port)
        }
        changed()
    }

    func stopTunnel() {
        settings.tunnelOn = false
        tunnel.stop()
        changed()
    }

    func regenerateToken() {
        settings.regenerateToken()
        mcp.forgetClients()
        changed()
    }

    func changed() {
        updateIcon()
        NotificationCenter.default.post(name: Self.changedNotification, object: self)
    }

    var serverSummary: String {
        guard settings.serverOn else { return "Baymac is off" }
        switch serverState {
        case .ready: return "Baymac is on"
        case .starting, .stopped: return "Starting…"
        case .failed(let message): return message
        }
    }

    var tunnelSummary: String {
        switch tunnel.state {
        case .off: return "Off"
        case .downloading: return "Downloading cloudflared…"
        case .starting: return "Connecting…"
        case .running(let url): return url
        case .failed(let message): return message
        }
    }

    // MARK: Menu bar icon

    private static func glyph(_ name: String, fallback: String) -> NSImage? {
        let image = Bundle.main.url(forResource: name, withExtension: "png").flatMap { NSImage(contentsOf: $0) }
            ?? NSImage(systemSymbolName: fallback, accessibilityDescription: nil)
        image?.size = NSSize(width: 18, height: 18)
        image?.isTemplate = true
        image?.accessibilityDescription = "Baymac"
        return image
    }

    private lazy var idleGlyph = Self.glyph("MenuBarIcon", fallback: "desktopcomputer")
    private lazy var busyGlyph = Self.glyph("MenuBarIconBusy", fallback: "cursorarrow.rays")

    /// An agent is acting now or did a moment ago.
    private var inUse: Bool { busyCount > 0 || Date().timeIntervalSince(lastUse) < Self.inUseLinger }

    /// The robot; it looks aside and shows a green dot while an agent is using the Mac, and dims while Baymac is off.
    private func updateIcon() {
        guard let button = status.button else { return }
        if inUseDot.superview == nil {
            // A view over the template glyph: a template image can't carry a colour of its own.
            button.addSubview(inUseDot)
            NSLayoutConstraint.activate([
                inUseDot.widthAnchor.constraint(equalToConstant: 9),
                inUseDot.heightAnchor.constraint(equalToConstant: 9),
                inUseDot.centerXAnchor.constraint(equalTo: button.centerXAnchor, constant: 8),
                inUseDot.centerYAnchor.constraint(equalTo: button.centerYAnchor, constant: 5),
            ])
        }
        inUseDot.isHidden = !inUse
        button.image = inUse ? busyGlyph : idleGlyph
        button.appearsDisabled = !settings.serverOn
        if button.image == nil { button.title = "B" }
        var tip = inUse ? "An agent is using this Mac" : settings.serverOn ? "Baymac is on" : "Baymac is off"
        if case .running = tunnel.state { tip += " · remote access on" }
        button.toolTip = tip
    }

    /// A quick check mark in the menu bar after copying something.
    func flashCopied() {
        status.button?.image = NSImage(systemSymbolName: "checkmark.circle", accessibilityDescription: "Copied")
        status.button?.appearsDisabled = false
        flashTimer?.invalidate()
        flashTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in self?.updateIcon() }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        buildMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        // Keep the agent list live while the menu is open.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refreshOpenMenu() }
        RunLoop.main.add(timer, forMode: .common)
        menuTimer = timer
    }

    func menuDidClose(_ menu: NSMenu) {
        menuTimer?.invalidate()
        menuTimer = nil
    }

    private func refreshOpenMenu() {
        let clients = mcp.activeClients()
        if clients.map(\.key) != shownClientKeys || serverSummary != shownSummary {
            buildMenu()
            return
        }
        for item in menu.items {
            if let key = item.representedObject as? String, let client = clients.first(where: { $0.key == key }) {
                item.attributedTitle = clientTitle(client)
            }
        }
        if shownActivityDate != activity.first?.date, let history = menu.item(withTag: 1) {
            history.submenu = activityMenu()
            shownActivityDate = activity.first?.date
        }
    }

    private func buildMenu() {
        menu.removeAllItems()
        shownSummary = serverSummary
        let power = item(isOn ? "Turn Off Baymac" : "Turn On Baymac", #selector(toggleServer))
        power.image = symbol("power", tint: isOn ? .systemGreen : .secondaryLabelColor)
        power.toolTip = serverSummary
        menu.addItem(power)
        if case .failed(let message) = serverState, isOn {
            let issue = item("Connection failed · Open Settings…", #selector(openSettings))
            issue.image = symbol("exclamationmark.triangle", tint: .systemOrange)
            issue.toolTip = message
            menu.addItem(issue)
        }

        let clients = mcp.activeClients()
        shownClientKeys = clients.map(\.key)
        if isOn {
            menu.addItem(.separator())
            menu.addItem(sectionTitle(clients.isEmpty ? "No connected agents" : "Connected agents · \(clients.count)"))
            for client in clients {
                let entry = NSMenuItem(title: client.name, action: nil, keyEquivalent: "")
                entry.attributedTitle = clientTitle(client)
                entry.representedObject = client.key
                entry.isEnabled = false
                entry.image = symbol(client.via == "tunnel" ? "globe" : "laptopcomputer", tint: .controlAccentColor)
                entry.toolTip = "\(client.name) · \(client.calls) calls"
                menu.addItem(entry)
            }
        }
        if Voice.shared.isBusy {
            let hush = item("Stop Talking", #selector(stopTalking))
            hush.image = symbol("speaker.slash", tint: .secondaryLabelColor)
            menu.addItem(hush)
        }
        shownActivityDate = activity.first?.date
        let history = item("Recent Activity", nil, submenu: activityMenu())
        history.tag = 1
        history.image = NSImage(systemSymbolName: "clock", accessibilityDescription: nil)
        menu.addItem(history)
        menu.addItem(.separator())
        let settingsItem = item("Settings…", #selector(openSettings), key: ",")
        settingsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        menu.addItem(settingsItem)
        menu.addItem(item("Quit Baymac", #selector(quit), key: "q"))
    }

    @objc private func stopTalking() {
        Voice.shared.stop()
    }

    private func clientTitle(_ client: ConnectedClient) -> NSAttributedString {
        let name = client.name == "codex-mcp-client" ? "Codex" : client.name.cell(limit: 30)
        let title = NSMutableAttributedString(string: name, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        let seconds = Int(Date().timeIntervalSince(client.lastSeen))
        let age = seconds < 5 ? "now" : seconds < 60 ? "\(seconds)s ago" : "1m ago"
        let route = client.via == "tunnel" ? "Remote" : "Direct"
        let using = Turns.shared.current().filter { $0.0.key == client.key }.map(\.1)
        let doing = using.isEmpty ? "" : " · using " + using.joined(separator: ", ")
        title.append(NSAttributedString(string: "   \(route) · \(age)\(doing)", attributes: [
            .font: NSFont.menuFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        return title
    }

    private func activityMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if activity.isEmpty {
            menu.addItem(sectionTitle("No recent activity"))
            return menu
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        for entry in activity.prefix(20) {
            let line = NSMenuItem(title: "\(formatter.string(from: entry.date))  \(entry.tool) \(entry.summary)".cell(limit: 70),
                                  action: nil, keyEquivalent: "")
            line.isEnabled = false
            line.image = symbol(entry.isError ? "xmark.circle" : "checkmark.circle", tint: entry.isError ? .systemRed : .secondaryLabelColor)
            line.toolTip = entry.client
            menu.addItem(line)
        }
        return menu
    }

    // MARK: Menu building blocks

    private func item(_ title: String, _ action: Selector?, key: String = "", submenu: NSMenu? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        item.submenu = submenu
        return item
    }

    private func sectionTitle(_ text: String) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor,
        ])
        item.isEnabled = false
        return item
    }

    private func symbol(_ name: String, tint: NSColor) -> NSImage? {
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)) else { return nil }
        let tinted = NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            tint.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        return tinted
    }

    // MARK: Actions

    @objc private func toggleServer() {
        settings.serverOn ? stopServer() : startServer()
    }

    func switchTunnel(to mode: Tunnel.Mode) {
        let wasActive = tunnel.state.isActive
        tunnel.mode = mode
        if wasActive {
            tunnel.stop()
            startTunnel()
        }
        changed()
    }

    @objc private func quit() {
        quitting = true
        NSApp.terminate(nil)
    }

    @objc private func openSettings() {
        showSettings(tab: .connect)
    }

    func showSettings(tab: SettingsWindow.Tab?) {
        if settingsWindow == nil {
            settingsWindow = SettingsWindow(app: self) { [weak self] in
                DispatchQueue.main.async { self?.settingsWindow = nil }
            }
        }
        settingsWindow?.show(tab: tab)
    }

    @objc func showOnboarding() {
        showOnboarding(page: nil)
    }

    func showOnboarding(page: Int?) {
        if onboarding == nil {
            onboarding = Onboarding(app: self) { [weak self] in
                DispatchQueue.main.async { self?.onboarding = nil }
            }
        }
        if let page { onboarding?.go(to: page) }
        onboarding?.show()
    }

    // MARK: Updates

    @objc func checkForUpdatesNow() {
        checkForUpdates(manual: true)
    }

    private func checkForUpdates(manual: Bool = false) {
        guard let releaseUpdates, !updateStatus.isBusy else { return }
        if manual {
            updateStatus = .checking
            changed()
        }
        releaseUpdates.check { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.updateStatus != .updating else { return }
                switch result {
                case .update(let update):
                    self.installUpdate(update)
                case .upToDate:
                    self.updateStatus = .upToDate
                case .failed:
                    if manual { self.updateStatus = .checkFailed }
                }
                self.changed()
            }
        }
    }

    /// Installs a newer release once no agent is mid-call, so nothing is cut off.
    private func installUpdate(_ update: ReleaseUpdates.Update) {
        updateStatus = .updating
        changed()
        AutoUpdate.prepare(update.diskImage) { [weak self] app in
            guard let self else { return }
            guard let app else {
                self.updateStatus = .installFailed(update.page)
                return self.changed()
            }
            self.launchUpdate(app, page: update.page)
        }
    }

    private func launchUpdate(_ app: URL, page: URL) {
        guard busyCount == 0 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.launchUpdate(app, page: page) }
            return
        }
        AutoUpdate.launch(app) { [weak self] launched in
            guard let self, !launched else { return }
            self.updateStatus = .installFailed(page)
            self.changed()
        }
    }
}
