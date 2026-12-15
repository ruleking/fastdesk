import AppKit
import ApplicationServices
import Network
import ServiceManagement

// fastdesk.app: a menu bar item that shares this Mac, and a small window to connect to another.
// It drives the same Host and Client as the command line.

final class AppUI: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private let defaults = UserDefaults.standard
    private var statusItem: NSStatusItem!

    // Sharing this Mac
    private var host: Host?
    private var hostProblem: String?
    private var controlledFrom: String?

    // Connecting to another Mac
    private var clients: [Client] = []
    private var connectWindow: NSWindow?
    private var browser: NWBrowser?
    private var found: [(name: String, endpoint: NWEndpoint)] = []
    private let addressBox = NSComboBox()
    private let keyField = NSTextField()
    private let grabBox = NSButton(checkboxWithTitle: "Send system shortcuts (⌘Tab, ⌘Space…) to the other Mac", target: nil, action: nil)
    private let fullscreenBox = NSButton(checkboxWithTitle: "Open full screen", target: nil, action: nil)
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let hintButton = NSButton(title: "Open Settings…", target: nil, action: nil)
    private let shareBox = NSButton(checkboxWithTitle: "Share this Mac, so another Mac can control it", target: nil, action: nil)
    private let shareNote = NSTextField(wrappingLabelWithString: "")

    static func run() -> Never {
        let app = NSApplication.shared
        let ui = AppUI()
        app.delegate = ui
        app.run()
        exit(0)
    }

    private var port: UInt16 { UInt16(clamping: defaults.integer(forKey: "port")) }
    private var sharing: Bool { defaults.bool(forKey: "share") }
    private var requireKey: Bool { defaults.bool(forKey: "requireKey") }
    private var ownName: String { Foundation.Host.current().localizedName ?? "" }

    func applicationDidFinishLaunching(_ note: Notification) {
        defaults.register(defaults: ["share": false, "requireKey": true, "grab": true, "port": 7878])
        NSApp.mainMenu = mainMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        refreshIcon()
        startBrowser()
        if sharing { startHost() }
        // A Mac that is being shared starts quietly; otherwise the first thing wanted is to connect.
        if !sharing { showConnect() }
        refreshPolicy()
        // The share line changes without an event (permission granted, address changed).
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            if self?.connectWindow?.isVisible == true { self?.refreshIcon() }
        }

        let env = ProcessInfo.processInfo.environment
        if let to = env["FASTDESK_UI_CONNECT"] {  // for tests: same path as the Connect button
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                self.addressBox.stringValue = to
                self.connect()
            }
        }
        if let dir = env["FASTDESK_UI_DUMP"] {  // for tests: what the UI shows, without a screenshot
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.dump(to: dir) }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showConnect() }
        return true
    }
    func applicationWillTerminate(_ note: Notification) { host?.stop() }

    /// In the Dock only while a window is open; otherwise just the menu bar item.
    private func refreshPolicy() {
        let windows = connectWindow?.isVisible == true || !clients.isEmpty
        let want: NSApplication.ActivationPolicy = windows ? .regular : .accessory
        if NSApp.activationPolicy() != want { NSApp.setActivationPolicy(want) }
    }

    private func refreshIcon() {
        let names = controlledFrom != nil ? ["dot.radiowaves.left.and.right", "display"] : ["display"]
        let image = names.lazy.compactMap { NSImage(systemSymbolName: $0, accessibilityDescription: "fastdesk") }.first
        image?.isTemplate = true
        statusItem.button?.image = image
        if image == nil { statusItem.button?.title = "fd" }
        statusItem.button?.appearsDisabled = !sharing
        shareBox.state = sharing ? .on : .off
        shareNote.stringValue = sharing ? shareLine() : "Also in the menu bar, under the screen icon."
    }

    // MARK: - Menus

    private func mainMenu() -> NSMenu {
        let main = NSMenu()
        func sub(_ title: String, _ items: [(String, Selector, String)]) {
            let m = NSMenu(title: title)
            for (t, s, k) in items { m.addItem(withTitle: t, action: s, keyEquivalent: k) }
            let item = NSMenuItem()
            item.submenu = m
            main.addItem(item)
        }
        sub("fastdesk", [("Quit fastdesk", #selector(NSApplication.terminate(_:)), "q")])
        sub("File", [
            ("Connect to a Mac…", #selector(showConnect), "n"),
            ("Close Window", #selector(NSWindow.performClose(_:)), "w"),
        ])
        sub("Edit", [
            ("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
            ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        return main
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        @discardableResult
        func add(_ title: String, _ action: Selector?, on: Bool = false, to m: NSMenu = menu) -> NSMenuItem {
            let item = m.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = action == nil ? nil : self
            item.state = on ? .on : .off
            return item
        }
        add("Connect to a Mac…", #selector(showConnect))
        menu.addItem(.separator())

        add("Share This Mac", #selector(toggleShare), on: sharing)
        if sharing {
            add(shareLine(), nil)
            if host != nil, !CGPreflightScreenCaptureAccess() {
                add("Allow Screen Recording…", #selector(openScreenRecording))
            }
            if host != nil, !AXIsProcessTrusted() {
                add("Allow Accessibility (mouse and keyboard)…", #selector(openAccessibility))
            }
        }
        let displays = NSMenu()
        let chosen = defaults.integer(forKey: "display")
        add("Main Display", #selector(chooseDisplay(_:)), on: chosen == 0, to: displays).tag = 0
        for s in NSScreen.screens {
            guard let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? Int else { continue }
            add(s.localizedName, #selector(chooseDisplay(_:)), on: chosen == id, to: displays).tag = id
        }
        add("Display", nil).submenu = displays
        add("Require Key", #selector(toggleRequireKey), on: requireKey)
        if requireKey { add("Copy Key", #selector(copyKey)) }
        menu.addItem(.separator())

        add("Start at Login", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled)
        menu.addItem(.separator())
        add("Quit fastdesk", #selector(quit))
    }

    private func shareLine() -> String {
        if let hostProblem { return hostProblem }
        if host != nil, !CGPreflightScreenCaptureAccess() { return "Allow Screen Recording for fastdesk, then quit and reopen it" }
        if host != nil, !AXIsProcessTrusted() { return "Allow Accessibility for fastdesk, or mouse and keyboard will not work" }
        if let controlledFrom { return "Controlled from \(controlledFrom)" }
        let ip = AppUI.localAddress()
        return ip.isEmpty ? "Waiting for a connection" : "Waiting for a connection at \(ip)"
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: - Sharing this Mac

    private func startHost() {
        host?.stop()
        hostProblem = nil
        controlledFrom = nil
        var o = HostOptions()
        o.port = port
        o.displayID = CGDirectDisplayID(defaults.integer(forKey: "display"))
        o.testPattern = defaults.bool(forKey: "testPattern")
        o.stats = true  // kept in ~/.fastdesk/host.log
        let key: String
        if !requireKey {
            key = openKey
        } else if let k = loadKey() {
            key = k
        } else {
            key = generateKey()
            saveKey(key)
        }
        let h = Host(options: o, key: key)
        h.onEvent = { [weak self, weak h] event in
            DispatchQueue.main.async {
                guard let self, let h, self.host === h else { return }
                switch event {
                case .client(let from): self.controlledFrom = from
                case .capturing: self.hostProblem = nil
                case .captureFailed:
                    self.hostProblem = CGPreflightScreenCaptureAccess()
                        ? "Cannot capture the screen" : "Needs Screen Recording permission, then quit and reopen"
                case .listenFailed: self.hostProblem = "Port \(self.port) is in use by another program"
                }
                self.refreshIcon()
            }
        }
        do {
            try h.run()
            host = h
        } catch {
            host = nil
            hostProblem = "Cannot share: \(error.localizedDescription)"
        }
        refreshIcon()
    }

    @objc private func toggleShare() {
        defaults.set(!sharing, forKey: "share")
        if sharing {
            startHost()
        } else {
            host?.stop()
            host = nil
            hostProblem = nil
            controlledFrom = nil
        }
        refreshIcon()
        updateFound()
    }

    @objc private func chooseDisplay(_ sender: NSMenuItem) {
        defaults.set(sender.tag, forKey: "display")
        if sharing { startHost() }
    }

    @objc private func toggleRequireKey() {
        if requireKey {
            let a = NSAlert()
            a.messageText = "Share without a key?"
            a.informativeText = "Anyone on this network will be able to view and control this Mac."
            a.addButton(withTitle: "Cancel")
            a.addButton(withTitle: "Share Without Key")
            NSApp.activate(ignoringOtherApps: true)
            guard a.runModal() == .alertSecondButtonReturn else { return }
        }
        defaults.set(!requireKey, forKey: "requireKey")
        if sharing { startHost() }
    }

    @objc private func copyKey() {
        let key: String
        if let k = loadKey() {
            key = k
        } else {
            key = generateKey()
            saveKey(key)
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(key, forType: .string)
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let a = NSAlert()
            a.messageText = "Could not change Start at Login"
            a.informativeText = "\(error.localizedDescription)\n\nMove fastdesk to the Applications folder and try again."
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
        }
    }

    private static func openPrivacy(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
    @objc private func openScreenRecording() { AppUI.openPrivacy("Privacy_ScreenCapture") }
    @objc private func openAccessibility() {
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(prompt)
        AppUI.openPrivacy("Privacy_Accessibility")
    }

    /// This Mac's address on the local network, for the menu.
    private static func localAddress() -> String {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return "" }
        defer { freeifaddrs(list) }
        var p = list
        while let a = p {
            defer { p = a.pointee.ifa_next }
            guard let sa = a.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                String(cString: a.pointee.ifa_name).hasPrefix("en")
            else { continue }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: name)
            }
        }
        return ""
    }

    // MARK: - Connecting to another Mac

    private func startBrowser() {
        let b = NWBrowser(for: .bonjour(type: bonjourType, domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let list: [(String, NWEndpoint)] = results.compactMap {
                if case .service(let name, _, _, _) = $0.endpoint { return (name, $0.endpoint) }
                return nil
            }
            DispatchQueue.main.async {
                self?.found = list.sorted { $0.0 < $1.0 }.map { (name: $0.0, endpoint: $0.1) }
                self?.updateFound()
            }
        }
        b.start(queue: .main)
        browser = b
    }

    private func updateFound() {
        // This Mac announces itself too while it is shared; connecting to yourself is no use.
        let names = found.map(\.name).filter { !(host != nil && $0 == ownName) }
        addressBox.removeAllItems()
        addressBox.addItems(withObjectValues: names)
        if addressBox.stringValue.isEmpty, let first = names.first { addressBox.stringValue = first }
    }

    @objc private func showConnect() {
        if connectWindow == nil { connectWindow = makeConnectWindow() }
        if addressBox.stringValue.isEmpty { addressBox.stringValue = defaults.string(forKey: "lastHost") ?? "" }
        updateFound()
        keyField.placeholderString = loadKey() == nil ? "shown on the other Mac: menu bar > Copy Key" : "saved — leave empty"
        grabBox.state = defaults.bool(forKey: "grab") ? .on : .off
        fullscreenBox.state = defaults.bool(forKey: "fullscreen") ? .on : .off
        updateHint()
        refreshIcon()
        NSApp.setActivationPolicy(.regular)
        connectWindow?.makeKeyAndOrderFront(nil)
        if ProcessInfo.processInfo.environment["FASTDESK_NOACTIVATE"] == nil { NSApp.activate(ignoringOtherApps: true) }
    }

    private func updateHint() {
        let needs = grabBox.state == .on && !AXIsProcessTrusted()
        hint.stringValue = needs
            ? "System shortcuts stay on this Mac until fastdesk is allowed under Privacy & Security > Accessibility."
            : ""
        hint.isHidden = !needs
        hintButton.isHidden = !needs
    }

    private func makeConnectWindow() -> NSWindow {
        addressBox.placeholderString = "Name or IP address"
        addressBox.completes = true
        addressBox.numberOfVisibleItems = 8
        addressBox.target = self
        addressBox.action = #selector(connect)
        keyField.target = self
        keyField.action = #selector(connect)
        grabBox.target = self
        grabBox.action = #selector(grabChanged)
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hint.textColor = .secondaryLabelColor
        hintButton.controlSize = .small
        hintButton.bezelStyle = .rounded
        hintButton.target = self
        hintButton.action = #selector(openAccessibility)
        let go = NSButton(title: "Connect", target: self, action: #selector(connect))
        go.keyEquivalent = "\r"
        let line = NSBox()
        line.boxType = .separator
        shareBox.target = self
        shareBox.action = #selector(toggleShare)
        shareNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        shareNote.textColor = .secondaryLabelColor

        func label(_ s: String) -> NSTextField {
            let l = NSTextField(labelWithString: s)
            l.alignment = .right
            return l
        }
        let grid = NSGridView(views: [
            [label("Mac:"), addressBox],
            [label("Key:"), keyField],
            [NSGridCell.emptyContentView, grabBox],
            [NSGridCell.emptyContentView, fullscreenBox],
            [NSGridCell.emptyContentView, hint],
            [NSGridCell.emptyContentView, hintButton],
            [NSGridCell.emptyContentView, go],
            [line, NSGridCell.emptyContentView],
            [label("This Mac:"), shareBox],
            [NSGridCell.emptyContentView, shareNote],
        ])
        grid.mergeCells(inHorizontalRange: NSRange(location: 0, length: 2), verticalRange: NSRange(location: 7, length: 1))
        grid.cell(for: line)?.xPlacement = .fill
        grid.rowSpacing = 10
        grid.columnSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.cell(for: go)?.xPlacement = .trailing
        grid.cell(for: hintButton)?.xPlacement = .leading
        grid.translatesAutoresizingMaskIntoConstraints = false

        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 240),
            styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "fastdesk"
        w.isReleasedWhenClosed = false
        w.delegate = self
        let content = NSView()
        content.addSubview(grid)
        w.contentView = content
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            grid.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            addressBox.widthAnchor.constraint(equalToConstant: 340),
            hint.widthAnchor.constraint(equalToConstant: 340),
            shareNote.widthAnchor.constraint(equalToConstant: 340),
        ])
        w.center()
        w.initialFirstResponder = addressBox
        return w
    }

    @objc private func grabChanged() { updateHint() }

    func windowWillClose(_ note: Notification) {
        // The window still counts as visible here.
        DispatchQueue.main.async { self.refreshPolicy() }
    }

    @objc private func connect() {
        var text = addressBox.stringValue.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else {
            NSSound.beep()
            return
        }
        var o = ClientOptions()
        o.port = port
        o.grab = grabBox.state == .on
        o.fullscreen = fullscreenBox.state == .on
        if let match = found.first(where: { $0.name == text }) {
            o.endpoint = match.endpoint
        } else if let colon = text.lastIndex(of: ":"), let p = UInt16(text[text.index(after: colon)...]), p > 0,
            text.filter({ $0 == ":" }).count == 1
        {
            o.port = p  // "address:port"
            text = String(text[..<colon])
        }
        o.host = text

        let typed = keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { saveKey(typed) }
        var keys: [String] = []
        if let k = typed.isEmpty ? loadKey() : typed { keys.append(k) }
        if !keys.contains(openKey) { keys.append(openKey) }  // for a Mac shared without a key

        defaults.set(addressBox.stringValue, forKey: "lastHost")
        defaults.set(o.grab, forKey: "grab")
        defaults.set(o.fullscreen, forKey: "fullscreen")
        keyField.stringValue = ""
        if o.grab, !AXIsProcessTrusted() {
            // Asks once; the shortcut forwarding starts working with the next connection.
            let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(prompt)
        }

        let c = Client(options: o, keys: keys)
        c.onClose = { [weak self, weak c] in
            DispatchQueue.main.async {
                self?.clients.removeAll { $0 === c }
                self?.refreshPolicy()
            }
        }
        clients.append(c)
        connectWindow?.orderOut(nil)
        c.open()
        refreshPolicy()
    }

    // MARK: - Test aid

    private func dump(to dir: String) {
        let menu = statusItem.menu!
        menuNeedsUpdate(menu)
        var lines: [String] = []
        func walk(_ m: NSMenu, _ indent: String) {
            for i in m.items {
                lines.append(indent + (i.isSeparatorItem ? "---" : (i.state == .on ? "✓ " : "  ") + i.title + (i.action == nil && i.submenu == nil ? "  (info)" : "")))
                if let s = i.submenu { walk(s, indent + "    ") }
            }
        }
        walk(menu, "")
        lines.append("windows: " + NSApp.windows.filter(\.isVisible).map { "\"\($0.title)\"" }.joined(separator: ", "))
        lines.append("found: " + found.map(\.name).joined(separator: ", "))
        try? lines.joined(separator: "\n").write(toFile: dir + "/ui.txt", atomically: true, encoding: .utf8)
        if let v = connectWindow?.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/connect.png"))
        }
    }
}
