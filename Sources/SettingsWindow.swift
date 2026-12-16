import AppKit

/// Settings in three tabs. Each option sits next to what it changes, so no tab depends on another.
/// General: what agents may do, permissions, startup and updates. Connect: Baymac on or off, its
/// addresses, token and agent setup. Remote Access: the tunnel.
final class SettingsWindow: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    enum Tab: Int, CaseIterable {
        case general, connect, remote

        var title: String {
            switch self {
            case .general: return "General"
            case .connect: return "Connect"
            case .remote: return "Remote Access"
            }
        }
    }

    private static let width: CGFloat = 514
    private let app: AppController
    private let onClose: () -> Void
    let window: NSWindow
    private let tabs = NSTabView()
    private lazy var picker = NSSegmentedControl(labels: Tab.allCases.map(\.title), trackingMode: .selectOne,
                                                 target: self, action: #selector(selectTab))
    private var selectedClient = Connection.Client.claudeCode
    private var selectedPlace = Connection.Place.local

    // General
    private let scriptsBox = NSButton()
    private let cursorBox = NSButton()
    private let backgroundBox = NSButton()
    private let returnBox = NSButton()
    private let speechBox = NSButton()
    private let captionsBox = NSButton()
    private let loginBox = NSButton()
    private let accessibilityRow = NSStackView()
    private let screenRow = NSStackView()
    private let updateLabel = UI.label("", size: 11.5, color: .secondaryLabelColor)
    private let updateButton = NSButton()

    // Connect
    private let serverStatus = UI.label("", weight: .medium)
    private let serverDot = NSImageView()
    private let serverButton = NSButton()
    private let portField = NSTextField()
    private let networkBox = NSButton()
    private let localAddress = UI.mono("", width: 280)
    private let networkAddress = UI.mono("", width: 280)
    private let remoteAddress = UI.mono("", width: 280)
    private var networkRow = NSView()
    private var remoteRow = NSView()
    private let tokenField = UI.mono("", width: 220)
    private var tokenVisible = false
    private let showTokenButton = NSButton()
    private let clientPopup = NSPopUpButton()
    private let placePopup = NSPopUpButton()
    private let snippetField = UI.mono("", width: SettingsWindow.width - 24)
    private var connectDetails = NSView()

    // Remote
    private let tunnelStatus = UI.label("", weight: .medium)
    private let tunnelDot = NSImageView()
    private let tunnelButton = NSButton()
    private let quickRadio = NSButton()
    private let customRadio = NSButton()
    private let hostnameField = NSTextField()
    private let tunnelTokenField = NSSecureTextField()
    private let customFields = NSStackView()
    private let customHint = UI.label("", size: 11.5, color: .systemOrange)

    init(app: AppController, onClose: @escaping () -> Void) {
        self.app = app
        self.onClose = onClose
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width + 78, height: 440),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        window.title = "Baymac Settings"
        window.isReleasedWhenClosed = false
        window.delegate = self
        build()
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: AppController.changedNotification, object: nil)
    }

    func show(tab: Tab?) {
        if let tab { picker.selectedSegment = tab.rawValue; selectTab() }
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
    }

    /// Lays out one tab without showing the window, for rendering pictures of Settings.
    func prepareSnapshot(tab: Int) {
        picker.selectedSegment = tab
        selectTab()
    }

    func windowWillClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self)
        onClose()
    }

    // MARK: Layout

    private func build() {
        tabs.tabViewType = .noTabsNoBorder
        picker.segmentStyle = .rounded
        picker.controlSize = .large
        picker.selectedSegment = Tab.connect.rawValue
        for (index, icon) in ["gearshape", "link", "globe"].enumerated() {
            picker.setImage(NSImage(systemSymbolName: icon, accessibilityDescription: nil), forSegment: index)
            picker.setWidth(index == 2 ? 172 : 136, forSegment: index)
        }
        for tab in Tab.allCases {
            let item = NSTabViewItem(identifier: tab.rawValue)
            item.label = tab.title
            let content: NSView
            switch tab {
            case .general: content = generalTab()
            case .connect: content = connectTab()
            case .remote: content = remoteTab()
            }
            let holder = NSView()
            content.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(content)
            NSLayoutConstraint.activate([
                content.topAnchor.constraint(equalTo: holder.topAnchor, constant: 18),
                content.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 20),
                content.trailingAnchor.constraint(lessThanOrEqualTo: holder.trailingAnchor, constant: -20),
                content.bottomAnchor.constraint(lessThanOrEqualTo: holder.bottomAnchor, constant: -18),
            ])
            item.view = holder
            tabs.addTabViewItem(item)
        }
        guard let content = window.contentView else { return }
        let divider = UI.separator()
        for view in [picker, divider, tabs] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            picker.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            picker.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            divider.topAnchor.constraint(equalTo: picker.bottomAnchor, constant: 14),
            divider.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            tabs.topAnchor.constraint(equalTo: divider.bottomAnchor),
            tabs.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 19),
            tabs.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -19),
            tabs.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        selectTab()
    }

    @objc private func selectTab() {
        tokenVisible = false
        tabs.selectTabViewItem(at: picker.selectedSegment)
        refresh()
    }

    private func fitTab() {
        guard let body = tabs.selectedTabViewItem?.view?.subviews.first else { return }
        let size = NSSize(width: Self.width + 78, height: max(395, ceil(body.fittingSize.height) + 106))
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        guard abs(frame.height - window.frame.height) > 1 else { return }
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true)
    }

    private func section(_ title: String) -> NSTextField {
        let label = UI.label(title, size: 15, weight: .semibold)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        return label
    }

    private func generalTab() -> NSView {
        configureCheckbox(scriptsBox, "Let agents run shell commands and AppleScript", #selector(toggleScripts))
        configureCheckbox(cursorBox, "Show where agents point", #selector(toggleCursor))
        configureCheckbox(backgroundBox, "Let agents work in the background", #selector(toggleBackground))
        configureCheckbox(returnBox, "Put my pointer back after an agent uses it", #selector(toggleReturn))
        configureCheckbox(speechBox, "Let agents talk to me", #selector(toggleSpeech))
        configureCheckbox(captionsBox, "Show captions while they talk", #selector(toggleCaptions))
        configureCheckbox(loginBox, "Open Baymac when I log in", #selector(toggleLogin))
        loginBox.isHidden = !LoginItem.isAvailable
        for row in [accessibilityRow, screenRow] {
            row.orientation = .horizontal
            row.spacing = 8
        }
        updateButton.bezelStyle = .rounded
        updateButton.title = "Check for Updates"
        updateButton.target = self
        updateButton.action = #selector(checkUpdates)

        return UI.column([
            UI.row([section("Permissions"), NSView(), UI.button("Setup Guide…", app, #selector(app.showOnboarding as () -> Void))]).fixedWidth(Self.width),
            accessibilityRow.fixedWidth(Self.width),
            UI.paragraph("Read what's in each app's window, click and type.", width: Self.width - 26, size: 11.5).indented(26),
            screenRow.fixedWidth(Self.width),
            UI.paragraph("Optional. Lets agents request screenshots of your display.", width: Self.width - 26, size: 11.5).indented(26),
            UI.separator().fixedWidth(Self.width),
            section("Automation"),
            scriptsBox,
            UI.paragraph("Turn this off to disable the run_shell and run_applescript tools.",
                         width: Self.width - 20, size: 11.5).indented(20),
            cursorBox,
            UI.paragraph("A blue Baymac pointer glides to each spot an agent moves, clicks, drags or scrolls, so you can tell its "
                + "clicks from yours. Screenshots leave it out.", width: Self.width - 20, size: 11.5).indented(20),
            UI.separator().fixedWidth(Self.width),
            section("Sharing the Mac"),
            backgroundBox,
            UI.paragraph("Agents click and type straight into an app's window, even behind yours, while you keep your pointer "
                + "and keyboard. Where an app needs the real pointer, the agent waits until you pause.",
                width: Self.width - 20, size: 11.5).indented(20),
            returnBox,
            speechBox,
            UI.paragraph("Agents can speak and play audio through your speakers, to explain what they're doing.",
                width: Self.width - 20, size: 11.5).indented(20),
            captionsBox.indented(20),
            UI.separator().fixedWidth(Self.width),
            loginBox,
            UI.separator().fixedWidth(Self.width),
            UI.row([
                UI.column([UI.label("Baymac \(ReleaseUpdates.versionLabel())", weight: .medium), updateLabel], spacing: 2),
                NSView(), updateButton,
            ]).fixedWidth(Self.width),
        ], spacing: 10)
    }

    private func connectTab() -> NSView {
        serverButton.bezelStyle = .rounded
        serverButton.target = self
        serverButton.action = #selector(toggleServer)
        serverDot.setContentHuggingPriority(.required, for: .horizontal)

        portField.stringValue = "\(Settings.shared.port)"
        portField.alignment = .center
        portField.translatesAutoresizingMaskIntoConstraints = false
        portField.widthAnchor.constraint(equalToConstant: 64).isActive = true
        portField.target = self
        portField.action = #selector(applyPort)
        portField.cell?.sendsActionOnEndEditing = true
        configureCheckbox(networkBox, "Let devices on my network connect", #selector(toggleNetwork))

        showTokenButton.bezelStyle = .rounded
        showTokenButton.target = self
        showTokenButton.action = #selector(toggleTokenVisible)
        clientPopup.addItems(withTitles: ["Claude Code", "Codex", "JSON (Cursor, VS Code…)", "URL (Claude.ai, ChatGPT)"])
        clientPopup.target = self
        clientPopup.action = #selector(refresh)
        placePopup.target = self
        placePopup.action = #selector(refresh)
        for popup in [clientPopup, placePopup] {   // size to their titles; the spacer takes the slack
            popup.setContentHuggingPriority(.required, for: .horizontal)
            popup.setContentCompressionResistancePriority(.required, for: .horizontal)
        }

        let labelWidth: CGFloat = 86
        func addressRow(_ title: String, _ field: NSTextField, _ action: Selector) -> NSView {
            UI.row([UI.label(title, size: 12, color: .secondaryLabelColor).fixedWidth(labelWidth), field, NSView(),
                    UI.button("Copy", self, action)]).fixedWidth(Self.width)
        }
        networkRow = addressRow("Your network", networkAddress, #selector(copyNetworkAddress))
        remoteRow = addressRow("Anywhere", remoteAddress, #selector(copyRemoteAddress))

        connectDetails = UI.column([
            section("Connection details"),
            addressRow("This Mac", localAddress, #selector(copyLocalAddress)),
            networkRow,
            remoteRow,
            UI.row([UI.label("Token", size: 12, color: .secondaryLabelColor).fixedWidth(labelWidth), tokenField, NSView(),
                    showTokenButton, UI.button("Copy", self, #selector(copyToken))]).fixedWidth(Self.width),
            UI.separator().fixedWidth(Self.width),
            section("Add Baymac to an agent"),
            UI.row([clientPopup, UI.label("on", color: .secondaryLabelColor), placePopup, NSView(),
                    UI.button("Copy Setup", self, #selector(copySnippet(_:)), primary: true)]).fixedWidth(Self.width),
            UI.card(snippetField, tint: .systemBlue),
            UI.row([UI.paragraph("Copy Setup includes your private token. Only share it with agents you trust.", width: 320, size: 11.5), NSView(),
                    UI.button("New Token…", self, #selector(regenerateToken))]).fixedWidth(Self.width),
        ], spacing: 10)

        return UI.column([
            UI.row([serverDot, serverStatus, NSView(), serverButton]).fixedWidth(Self.width),
            UI.row([UI.label("Port", size: 12, color: .secondaryLabelColor), portField, NSView().fixedWidth(12), networkBox]),
            UI.separator().fixedWidth(Self.width),
            connectDetails,
        ], spacing: 10)
    }

    private func remoteTab() -> NSView {
        tunnelButton.bezelStyle = .rounded
        tunnelButton.target = self
        tunnelButton.action = #selector(toggleTunnel)
        tunnelDot.setContentHuggingPriority(.required, for: .horizontal)

        quickRadio.setButtonType(.radio)
        quickRadio.title = "Free Cloudflare tunnel"
        quickRadio.target = self
        quickRadio.action = #selector(chooseQuick)
        customRadio.setButtonType(.radio)
        customRadio.title = "My own Cloudflare tunnel"
        customRadio.target = self
        customRadio.action = #selector(chooseCustom)

        hostnameField.placeholderString = "mac.example.com"
        hostnameField.stringValue = Tunnel.shared.customHostname
        tunnelTokenField.placeholderString = "Tunnel token, or its whole install command"
        tunnelTokenField.stringValue = Tunnel.shared.customToken
        for field in [hostnameField, tunnelTokenField] as [NSTextField] {
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 320).isActive = true
            field.delegate = self
        }
        customFields.orientation = .vertical
        customFields.alignment = .leading
        customFields.spacing = 8
        for view in [
            UI.row([UI.label("Hostname", size: 12, color: .secondaryLabelColor).fixedWidth(90), hostnameField]),
            UI.row([UI.label("Token", size: 12, color: .secondaryLabelColor).fixedWidth(90), tunnelTokenField]),
            UI.paragraph("In Cloudflare Zero Trust › Networks › Tunnels, create a tunnel. Give it a public hostname whose service is "
                + "http://localhost:\(Settings.shared.port), then copy the token from the install command.",
                width: Self.width - 22, size: 11.5),
        ] { customFields.addArrangedSubview(view) }

        return UI.column([
            UI.row([tunnelDot, tunnelStatus, NSView(), tunnelButton]).fixedWidth(Self.width),
            customHint,
            UI.paragraph("Gives Baymac a public address, so agents in the cloud or on other computers can reach this Mac. "
                + "They still need the token.", width: Self.width),
            UI.separator().fixedWidth(Self.width),
            section("Cloudflare Tunnel"),
            quickRadio,
            UI.paragraph("No account needed. The address changes every time it starts.", width: Self.width - 22, size: 11.5)
                .indented(22),
            customRadio,
            UI.paragraph("Uses your domain, so the address stays the same.", width: Self.width - 22, size: 11.5).indented(22),
            customFields.indented(22),
            UI.callout("exclamationmark.shield", "While it's on, anyone with the address and token can see and control this Mac. "
                + "Turn it off when you're done, and make a new token if the token leaks.", tint: .systemOrange, width: Self.width),
        ], spacing: 10)
    }

    private func configureCheckbox(_ box: NSButton, _ title: String, _ action: Selector) {
        box.setButtonType(.switch)
        box.title = title
        box.target = self
        box.action = action
    }

    // MARK: Refresh

    @objc private func refresh() {
        let settings = Settings.shared
        let tunnel = Tunnel.shared

        // General
        scriptsBox.state = settings.allowScripts ? .on : .off
        cursorBox.state = settings.showAgentCursor ? .on : .off
        backgroundBox.state = settings.workInBackground ? .on : .off
        returnBox.state = settings.returnPointer ? .on : .off
        speechBox.state = settings.allowSpeech ? .on : .off
        captionsBox.state = settings.showCaptions ? .on : .off
        captionsBox.isEnabled = settings.allowSpeech
        loginBox.state = LoginItem.isEnabled ? .on : .off
        let accessibility = Permissions.accessibility
        let screen = Permissions.screenRecording
        fill(accessibilityRow, [UI.status(accessibility, accessibility ? "Accessibility is on" : "Accessibility is off"), NSView(),
                                accessibility ? nil : UI.button("Allow…", self, #selector(grantAccessibility))])
        fill(screenRow, [UI.status(screen, screen ? "Screen Recording is on" : "Screen Recording is off", pending: !screen), NSView(),
                         screen ? nil : Permissions.awaitingScreenRestart
                            ? UI.button("Reopen Baymac", app, #selector(AppController.reopen))
                            : UI.button("Allow…", self, #selector(grantScreen))])
        updateLabel.stringValue = app.updateStatus == .unavailable ? "Builds from source don't update themselves." : app.updateStatus.label
        updateButton.isHidden = app.updateStatus == .unavailable
        updateButton.isEnabled = !app.updateStatus.isBusy
        if case .installFailed = app.updateStatus {
            updateButton.title = "Download Update…"
        } else {
            updateButton.title = "Check for Updates"
        }

        // Connect
        let on = settings.serverOn
        if !on { tokenVisible = false }
        serverStatus.stringValue = app.serverSummary
        let statusColor: NSColor
        switch app.serverState {
        case .ready: statusColor = .systemGreen
        case .failed: statusColor = .systemOrange
        default: statusColor = .systemYellow
        }
        serverDot.image = dotImage(on ? statusColor : .tertiaryLabelColor)
        serverButton.title = on ? "Turn Off" : "Turn On"
        if portField.currentEditor() == nil { portField.stringValue = "\(settings.port)" }
        networkBox.state = settings.allowNetwork ? .on : .off
        connectDetails.isHidden = !on
        localAddress.stringValue = Connection.endpoint(.local) ?? ""
        networkAddress.stringValue = Connection.endpoint(.network) ?? ""
        networkRow.isHidden = Connection.endpoint(.network) == nil
        remoteAddress.stringValue = Connection.endpoint(.remote) ?? ""
        remoteRow.isHidden = Connection.endpoint(.remote) == nil
        tokenField.stringValue = tokenVisible ? settings.token : String(repeating: "•", count: 16)
        showTokenButton.title = tokenVisible ? "Hide" : "Show"

        // Only places that work right now; the choice survives refreshes.
        let places = Connection.Place.allCases.filter { Connection.endpoint($0) != nil }
        let chosen = placePopup.selectedItem?.representedObject as? String
        placePopup.removeAllItems()
        for place in places {
            placePopup.addItem(withTitle: place == .local ? "this Mac" : place == .network ? "my network" : "any computer")
            placePopup.lastItem?.representedObject = place.rawValue
        }
        if let index = places.firstIndex(where: { $0.rawValue == chosen }) { placePopup.selectItem(at: index) }
        let place = places.first(where: { $0.rawValue == placePopup.selectedItem?.representedObject as? String }) ?? .local
        let clients = Connection.Client.allCases
        let client = clients[max(0, min(clientPopup.indexOfSelectedItem, clients.count - 1))]
        selectedClient = client
        selectedPlace = place
        snippetField.stringValue = Connection.snippet(client, place: place, hideToken: !tokenVisible) ?? ""
        snippetField.isSelectable = tokenVisible

        // Remote
        tunnelStatus.stringValue = tunnel.state == .off ? "Remote access is off" : app.tunnelSummary.cell(limit: 70)
        let color: NSColor
        switch tunnel.state {
        case .running: color = .systemGreen
        case .off: color = .tertiaryLabelColor
        case .failed: color = .systemOrange
        default: color = .systemYellow
        }
        tunnelDot.image = dotImage(color)
        quickRadio.state = tunnel.mode == .quick ? .on : .off
        customRadio.state = tunnel.mode == .custom ? .on : .off
        customFields.isHidden = tunnel.mode != .custom
        let needsSetup = tunnel.mode == .custom && !tunnel.isCustomConfigured
        customHint.stringValue = needsSetup ? "Fill in your tunnel's hostname and token below to turn it on." : ""
        customHint.isHidden = !needsSetup || tunnel.state.isActive
        tunnelButton.title = tunnel.state.isActive ? "Turn Off" : "Turn On"
        tunnelButton.isEnabled = tunnel.state.isActive || !needsSetup
        fitTab()
    }

    private func fill(_ row: NSStackView, _ views: [NSView?]) {
        row.arrangedSubviews.forEach { $0.removeFromSuperview() }
        views.compactMap { $0 }.forEach(row.addArrangedSubview)
    }

    private func dotImage(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
    }

    // MARK: Actions

    @objc private func toggleServer() { Settings.shared.serverOn ? app.stopServer() : app.startServer() }

    @objc private func applyPort() {
        guard let port = Int(portField.stringValue.trimmingCharacters(in: .whitespaces)), (1024...65535).contains(port) else {
            NSSound.beep()
            portField.stringValue = "\(Settings.shared.port)"
            return
        }
        guard port != Settings.shared.port else { return }
        Settings.shared.port = port
        app.restartServer()
    }

    @objc private func toggleNetwork() {
        Settings.shared.allowNetwork = networkBox.state == .on
        app.restartServer()
    }

    @objc private func toggleCursor() {
        Settings.shared.showAgentCursor = cursorBox.state == .on
        refresh()
    }

    @objc private func toggleBackground() {
        Settings.shared.workInBackground = backgroundBox.state == .on
        refresh()
    }

    @objc private func toggleReturn() {
        Settings.shared.returnPointer = returnBox.state == .on
        refresh()
    }

    @objc private func toggleSpeech() {
        Settings.shared.allowSpeech = speechBox.state == .on
        if !Settings.shared.allowSpeech { Voice.shared.stop() }
        refresh()
    }

    @objc private func toggleCaptions() {
        Settings.shared.showCaptions = captionsBox.state == .on
        refresh()
    }

    @objc private func toggleScripts() {
        Settings.shared.allowScripts = scriptsBox.state == .on
        refresh()
    }

    @objc private func toggleLogin() {
        LoginItem.set(loginBox.state == .on)
        refresh()
    }

    @objc private func checkUpdates() {
        if case .installFailed(let page) = app.updateStatus {
            NSWorkspace.shared.open(page)
        } else {
            app.checkForUpdatesNow()
        }
    }

    private func copy(_ text: String) {
        guard !text.isEmpty else { return NSSound.beep() }
        Connection.copy(text)
        app.flashCopied()
    }

    @objc private func copyLocalAddress() { copy(localAddress.stringValue) }
    @objc private func copyNetworkAddress() { copy(networkAddress.stringValue) }
    @objc private func copyRemoteAddress() { copy(remoteAddress.stringValue) }
    @objc private func copyToken() { copy(Settings.shared.token) }
    @objc private func copySnippet(_ sender: NSButton) {
        guard let text = Connection.snippet(selectedClient, place: selectedPlace) else { return NSSound.beep() }
        copy(text)
        UI.confirmCopy(sender)
    }

    @objc private func toggleTokenVisible() {
        tokenVisible.toggle()
        refresh()
    }

    @objc private func regenerateToken() {
        let alert = NSAlert()
        alert.messageText = "Make a new token?"
        alert.informativeText = "Agents using the current token stop working until you give them the new one."
        alert.addButton(withTitle: "New Token")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            self.app.regenerateToken()
            self.refresh()
        }
    }

    @objc private func chooseQuick() { app.switchTunnel(to: .quick) }

    @objc private func chooseCustom() {
        saveCustomFields()
        if Tunnel.shared.isCustomConfigured {
            app.switchTunnel(to: .custom)
        } else {
            Tunnel.shared.mode = .custom
            refresh()
            window.makeFirstResponder(hostnameField.stringValue.isEmpty ? hostnameField : tunnelTokenField)
        }
    }

    /// The tunnel fields save as you type; a running tunnel picks them up next time it starts.
    func controlTextDidChange(_ notification: Notification) {
        Tunnel.shared.customHostname = hostnameField.stringValue
        Tunnel.shared.customToken = tunnelTokenField.stringValue
        refresh()
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        saveCustomFields()
    }

    private func saveCustomFields() {
        Tunnel.shared.customHostname = hostnameField.stringValue
        Tunnel.shared.customToken = tunnelTokenField.stringValue
        hostnameField.stringValue = Tunnel.shared.customHostname
        tunnelTokenField.stringValue = Tunnel.shared.customToken
    }

    @objc private func toggleTunnel() {
        if Tunnel.shared.state.isActive {
            app.stopTunnel()
        } else {
            if Tunnel.shared.mode == .custom { saveCustomFields() }
            app.startTunnel()
        }
    }

    @objc private func grantAccessibility() { Permissions.requestAccessibility() }
    @objc private func grantScreen() { Permissions.requestScreenRecording(); refresh() }
}

extension NSView {
    func fixedWidth(_ width: CGFloat) -> NSView {
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: width).isActive = true
        return self
    }

    func indented(_ amount: CGFloat) -> NSView {
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.widthAnchor.constraint(equalToConstant: amount).isActive = true
        let row = NSStackView(views: [spacer, self])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 0
        return row
    }
}
