import AppKit

/// The setup guide: what Baymac does, its two permissions, connecting a first agent, and optional
/// remote access. Follows System Settings live, so a page moves on as soon as a switch is turned on.
final class Onboarding: NSObject, NSWindowDelegate {
    enum Page: Int, CaseIterable { case welcome, accessibility, screen, connect, remote, done }

    private static let bodyWidth: CGFloat = 520
    private let app: AppController
    private let onClose: () -> Void
    let window: NSWindow
    private var page = Page.welcome
    private let body = NSStackView()
    private let bar = NSStackView()
    private let dots = PageDots(count: Page.allCases.count)
    private let backButton = NSButton(title: "Back", target: nil, action: nil)
    private let nextButton = NSButton(title: "Continue", target: nil, action: nil)
    private var timer: Timer?
    private var signature = ""
    private var client = Connection.Client.claudeCode

    init(app: AppController, onClose: @escaping () -> Void) {
        self.app = app
        self.onClose = onClose
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.bodyWidth + 80, height: 480),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        window.title = "Set Up Baymac"
        window.isReleasedWhenClosed = false
        window.delegate = self
        layout()
        NotificationCenter.default.addObserver(self, selector: #selector(refreshNotification), name: AppController.changedNotification, object: nil)
    }

    var currentPage: Int { page.rawValue }

    func go(to page: Int) {
        self.page = Page(rawValue: page) ?? .welcome
    }

    func show() {
        render(force: true)
        NSApp.activate(ignoringOtherApps: true)
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
        guard timer == nil else { return }
        // Permissions change in System Settings; follow along.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.render(force: false) }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        NotificationCenter.default.removeObserver(self)
        onClose()
    }

    @objc private func refreshNotification() { render(force: false) }

    /// Lays out one page without showing the window, for rendering pictures of the guide.
    func prepareSnapshot(page: Int) {
        self.page = Page(rawValue: page) ?? .welcome
        render(force: true)
    }

    // MARK: Layout

    private func layout() {
        guard let content = window.contentView else { return }
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 12
        backButton.bezelStyle = .rounded
        backButton.target = self
        backButton.action = #selector(goBack)
        nextButton.bezelStyle = .rounded
        nextButton.target = self
        nextButton.action = #selector(goNext)
        bar.orientation = .horizontal
        bar.addView(dots, in: .leading)
        bar.addView(backButton, in: .trailing)
        bar.addView(nextButton, in: .trailing)
        let divider = UI.separator()
        for view in [body, divider, bar] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: content.topAnchor, constant: 30),
            body.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 40),
            body.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -40),
            divider.topAnchor.constraint(greaterThanOrEqualTo: body.bottomAnchor, constant: 26),
            divider.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -12),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            nextButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 96),
        ])
    }

    /// Redraws when what the page shows has changed, so text stays selectable in between.
    private func render(force: Bool) {
        let accessibility = Permissions.accessibility
        let screen = Permissions.screenRecording
        let next = "\(page)|\(accessibility)|\(screen)|\(Settings.shared.serverOn)|\(app.serverSummary)|\(app.tunnelSummary)|\(client)"
            + "|\(app.mcp.activeClients().count)"
        guard force || next != signature else { return }
        let gained = signature.contains("|false|") && (page == .accessibility && accessibility || page == .screen && screen)
        signature = next

        body.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let views = makePage(accessibility: accessibility, screen: screen)
        views.forEach(body.addArrangedSubview)
        if views.count > 1 { body.setCustomSpacing(18, after: views[0]) }

        backButton.isHidden = page == .welcome
        let waiting = (page == .accessibility && !accessibility) || (page == .screen && !screen)
        switch page {
        case .welcome: nextButton.title = "Get Started"
        case .accessibility, .screen: nextButton.title = waiting ? "Skip for Now" : "Continue"
        case .remote: nextButton.title = Tunnel.shared.state.isActive ? "Continue" : "Skip"
        case .done: nextButton.title = "Finish"
        default: nextButton.title = "Continue"
        }
        nextButton.keyEquivalent = waiting ? "" : "\r"
        dots.current = page.rawValue
        fitWindow()
        // Back from System Settings with the switch on: bring the guide forward again.
        if gained, window.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func fitWindow() {
        body.layoutSubtreeIfNeeded()
        let height = 30 + ceil(body.fittingSize.height) + 26 + 1 + 12 + 30 + 14
        var frame = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: Self.bodyWidth + 80, height: max(height, 300)))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        guard abs(frame.height - window.frame.height) > 1 else { return }
        window.setFrame(frame, display: true, animate: window.isVisible)
    }

    // MARK: Pages

    private func makePage(accessibility: Bool, screen: Bool) -> [NSView] {
        let width = Self.bodyWidth
        switch page {
        case .welcome:
            return [
                appIcon(),
                UI.heading("Welcome to Baymac"),
                UI.paragraph("Baymac lets AI agents use this Mac the way you do. They read apps, look at the screen, click, type and run "
                    + "things, through MCP.", width: width),
                bullet("bolt.horizontal.circle", "Turn it on, copy the address and token, and give them to your agent."),
                bullet("globe", "Remote access lets agents in the cloud or on another computer reach this Mac too."),
                bullet("menubar.arrow.up.rectangle", "Baymac lives in the menu bar. Turn it off there any time."),
            ]

        case .accessibility:
            var views: [NSView] = [
                UI.tile("accessibility", .systemIndigo),
                UI.heading("Let agents use apps"),
                UI.paragraph("Accessibility access lets Baymac read what's in each app's window and click and type for your agents.", width: width),
            ]
            if accessibility {
                views.append(UI.status(true, "Accessibility is on."))
            } else {
                views.append(steps(Permissions.isModernSettings
                    ? ["Privacy & Security", "Accessibility", "Switch on Baymac"]
                    : ["Security & Privacy › Privacy", "Accessibility", "Tick Baymac"]))
                views.append(waitingRow("Open Settings", #selector(grantAccessibility)))
                views.append(UI.paragraph("Not in the list? Click + and choose Baymac from Applications. Already on but not working? "
                    + "Remove it with −, then add it again.", width: width, size: 11.5))
            }
            return views

        case .screen:
            var views: [NSView] = [
                UI.tile("camera.viewfinder", .systemPurple),
                UI.heading("Let agents see the screen"),
                UI.paragraph("Screen Recording lets Baymac take screenshots when an agent needs to see images, layouts or apps "
                    + "that don't describe themselves. Nothing is recorded or kept.", width: width),
            ]
            if screen {
                views.append(UI.status(true, "Screen Recording is on."))
            } else {
                views.append(steps(Permissions.isModernSettings
                    ? ["Privacy & Security", "Screen & System Audio Recording", "Switch on Baymac"]
                    : ["Security & Privacy › Privacy", "Screen Recording", "Tick Baymac"]))
                views.append(waitingRow("Open Settings", #selector(grantScreen)))
                if Permissions.awaitingScreenRestart {
                    views.append(UI.row([
                        UI.paragraph("Switched it on? macOS only lets Baymac use it after reopening.", width: width - 150, size: 11.5),
                        NSView(),
                        UI.button("Reopen Baymac", app, #selector(AppController.reopen)),
                    ]).fixedWidth(width))
                } else {
                    views.append(UI.paragraph("macOS then asks to quit and reopen Baymac. Choose Quit & Reopen and the guide comes back here.",
                                              width: width, size: 11.5))
                }
            }
            return views

        case .connect:
            var views: [NSView] = [
                UI.tile("link", .systemTeal),
                UI.heading("Connect an agent"),
            ]
            guard Settings.shared.serverOn else {
                views.append(UI.paragraph("Turn Baymac on to get its address.", width: width))
                views.append(UI.button("Turn On Baymac", self, #selector(startServer), primary: true))
                return views
            }
            views.append(UI.paragraph("Give your agent this setup. It includes the address and your private token.", width: width))
            let picker = NSSegmentedControl(labels: ["Claude Code", "Codex", "JSON", "URL"], trackingMode: .selectOne,
                                            target: self, action: #selector(pickClient(_:)))
            picker.selectedSegment = Connection.Client.allCases.firstIndex(of: client) ?? 0
            views.append(picker)
            let text = Connection.snippet(client, place: .local) ?? ""
            let code = UI.mono(text, width: width - 24)
            views.append(UI.card(code, tint: .labelColor))
            var note = "Then ask your agent something like “Open Notes and write a shopping list.”"
            switch client {
            case .claudeCode: note = "Paste it into Terminal and press Return. " + note
            case .codex: note = "Add it to ~/.codex/config.toml. " + note
            case .json: note = "Add it to your client's MCP settings. " + note
            case .urlWithToken: note = "For apps that only take a URL. Claude.ai and ChatGPT connectors need remote access (next page)."
            }
            views.append(UI.row([UI.button("Copy", self, #selector(copySnippet), primary: true),
                                 UI.paragraph(note, width: width - 90, size: 11.5)]))
            let connected = app.mcp.activeClients()
            if let first = connected.first {
                views.append(UI.status(true, "\(first.name) is connected."))
            } else {
                views.append(UI.status(false, "Waiting for an agent to connect…", pending: true))
            }
            return views

        case .remote:
            var views: [NSView] = [
                UI.tile("globe", .systemGreen),
                UI.heading("Reach this Mac from anywhere"),
                UI.paragraph("Optional. A free Cloudflare tunnel gives Baymac a public address, so agents in the cloud, Claude.ai and "
                    + "other computers can connect, with the token. To use your own domain, go to Settings › Remote Access.",
                             width: width),
            ]
            switch Tunnel.shared.state {
            case .running(let url):
                views.append(UI.status(true, "Remote access is on."))
                views.append(UI.card(UI.mono(url + "/mcp", width: width - 24), tint: .systemGreen))
                views.append(UI.row([UI.button("Copy Address", self, #selector(copyRemote)),
                                     UI.button("Turn Off", self, #selector(stopTunnel))]))
            case .off:
                views.append(UI.button("Turn On Remote Access", self, #selector(startTunnel), primary: true))
            case .failed(let message):
                views.append(UI.status(false, message.cell(limit: 80)))
                views.append(UI.button("Try Again", self, #selector(startTunnel)))
            default:
                views.append(UI.status(false, app.tunnelSummary, pending: true))
            }
            views.append(UI.callout("exclamationmark.shield", "Anyone with the address and token can control this Mac. Turn remote access "
                + "off in the menu bar when you don't need it.", tint: .systemOrange, width: width))
            return views

        case .done:
            let ready = accessibility && screen
            var views: [NSView] = [
                UI.tile(ready ? "checkmark.seal.fill" : "exclamationmark.triangle.fill", ready ? .systemGreen : .systemOrange),
                UI.heading(ready ? "You're all set" : "Almost there"),
            ]
            views.append(UI.status(accessibility, accessibility ? "Agents can use apps." : "Accessibility is off: agents can't click or read apps."))
            views.append(UI.status(screen, screen ? "Agents can see the screen." : "Screen Recording is off: no screenshots."))
            views.append(UI.status(Settings.shared.serverOn, Settings.shared.serverOn ? "Baymac is on." : "Baymac is off.",
                                   pending: !Settings.shared.serverOn))
            views.append(UI.paragraph("Everything is in the menu bar: turning Baymac on and off, connected agents, remote access and Settings.",
                                      width: Self.bodyWidth))
            return views
        }
    }

    /// The app's own icon, the size of the other pages' tiles (its artwork fills 824 of 1024 px).
    private func appIcon() -> NSView {
        let view = NSImageView(image: NSApp.applicationIconImage)
        view.imageScaling = .scaleProportionallyUpOrDown
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([view.widthAnchor.constraint(equalToConstant: 78), view.heightAnchor.constraint(equalToConstant: 78)])
        let holder = NSView()
        holder.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(view)
        NSLayoutConstraint.activate([
            holder.widthAnchor.constraint(equalToConstant: 64), holder.heightAnchor.constraint(equalToConstant: 64),
            view.centerXAnchor.constraint(equalTo: holder.centerXAnchor), view.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
        ])
        return holder
    }

    private func bullet(_ symbol: String, _ text: String) -> NSView {
        let row = UI.row([UI.symbol(symbol, .controlAccentColor), UI.paragraph(text, width: Self.bodyWidth - 30)])
        row.alignment = .top
        return row
    }

    private func steps(_ items: [String]) -> NSView {
        let views = items.enumerated().map { index, text -> NSView in
            UI.row([StepNumber(index + 1), UI.label(text, size: 12.5, weight: .medium)], spacing: 6)
        }
        return UI.row(views, spacing: 16)
    }

    private func waitingRow(_ title: String, _ action: Selector) -> NSView {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        return UI.row([UI.button(title, self, action, primary: true), spinner, UI.label("Waiting…", size: 11.5, color: .secondaryLabelColor)])
    }

    // MARK: Actions

    @objc private func goNext() {
        guard let next = Page(rawValue: page.rawValue + 1) else {
            window.close()
            return
        }
        // Connecting needs the server on; start it rather than show an empty page.
        if next == .connect, !Settings.shared.serverOn { app.startServer() }
        page = next
        render(force: true)
    }

    @objc private func goBack() {
        guard let previous = Page(rawValue: page.rawValue - 1) else { return }
        page = previous
        render(force: true)
    }

    @objc private func grantAccessibility() { Permissions.requestAccessibility() }
    @objc private func grantScreen() { Permissions.requestScreenRecording() }
    @objc private func startServer() { app.startServer() }
    @objc private func startTunnel() { app.startTunnel() }
    @objc private func stopTunnel() { app.stopTunnel() }

    @objc private func pickClient(_ sender: NSSegmentedControl) {
        let all = Connection.Client.allCases
        client = all[max(0, min(sender.selectedSegment, all.count - 1))]
        render(force: true)
    }

    @objc private func copySnippet() {
        guard let text = Connection.snippet(client, place: .local) else { return }
        Connection.copy(text)
        app.flashCopied()
    }

    @objc private func copyRemote() {
        guard let url = Connection.endpoint(.remote) else { return }
        Connection.copy(url)
        app.flashCopied()
    }
}

private final class StepNumber: NSView {
    private let number: Int

    init(_ number: Int) {
        self.number = number
        super.init(frame: .zero)
        setContentHuggingPriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: 20, height: 20) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlAccentColor.setFill()
        NSBezierPath(ovalIn: bounds).fill()
        let text = "\(number)" as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .bold), .foregroundColor: NSColor.white]
        let size = text.size(withAttributes: attributes)
        text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attributes)
    }
}
