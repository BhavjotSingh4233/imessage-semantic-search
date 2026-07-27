import AppKit
import SwiftUI
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private let server = ServerManager()
    private lazy var viewModel = SearchViewModel(server: server)

    private var statusItem: NSStatusItem?
    private var statusMenuItem: NSMenuItem?
    private var panel: SearchPanel?
    private var hotKey: HotKey?
    private var keyMonitor: Any?
    private var signalSources: [DispatchSourceSignal] = []
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu-bar-only: no Dock icon, no app menu. `LSUIElement` in Info.plist does
        // this for the packaged .app; this call makes `swift run` behave the same.
        NSApp.setActivationPolicy(.accessory)

        installStatusItem()
        installSignalHandlers()
        registerHotKey()

        // Spotlight-style: a successful jump into Messages closes the popup.
        viewModel.onDidOpenConversation = { [weak self] in
            MainActor.assumeIsolated { self?.hidePanel() }
        }

        // Requirement 3: launch the backend eagerly, not on first hotkey press
        // (README_SERVER.md §1 — lazy launch would put an ~8s stall in front of the
        // user's first query).
        server.start()

        server.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                MainActor.assumeIsolated { self?.updateStatusUI(state) }
            }
            .store(in: &cancellables)

        NSLog("[MessageSearch] launched · project=%@ · port=%d · hotkey=%@",
              Config.projectDir.path, Config.port, Config.hotKeyDisplay)

        runSelfTestIfRequested()
        runDeeplinkOpenIfRequested()
    }

    func applicationWillTerminate(_ notification: Notification) {
        shutdown()
    }

    /// Nothing to reopen — the popup is hotkey-driven.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private var didShutdown = false
    private func shutdown() {
        guard !didShutdown else { return }
        didShutdown = true
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        hotKey?.unregister()
        server.stop()                 // SIGTERM the child; never orphan it
        NSLog("[MessageSearch] shut down")
    }

    /// `swift run` gets Ctrl-C (SIGINT); `kill <pid>` gets SIGTERM. Neither routes
    /// through applicationWillTerminate, so handle both explicitly. SIGKILL cannot be
    /// caught — that one case can orphan the server (documented in README_APP.md).
    private func installSignalHandlers() {
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.shutdown()
                    exit(0)
                }
            }
            src.resume()
            signalSources.append(src)
        }
    }

    // MARK: - Status item

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(
                systemSymbolName: "text.bubble.fill",
                accessibilityDescription: "Message Search"
            )
            button.image?.isTemplate = true
            button.toolTip = "Message Search — \(Config.hotKeyDisplay)"
        }

        let menu = NSMenu()

        let status = NSMenuItem(title: "Starting…", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        statusMenuItem = status

        menu.addItem(.separator())

        let search = NSMenuItem(
            title: "Search…",
            action: #selector(showPanelFromMenu),
            keyEquivalent: " "
        )
        search.keyEquivalentModifierMask = [.command, .shift]
        search.target = self
        menu.addItem(search)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit Message Search", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        item.menu = menu
        statusItem = item
    }

    private func updateStatusUI(_ state: ServerState) {
        statusMenuItem?.title = state.summary
        if case .failed = state {
            statusItem?.button?.image = NSImage(
                systemSymbolName: "exclamationmark.bubble.fill",
                accessibilityDescription: "Message Search — server unavailable"
            )
            statusItem?.button?.image?.isTemplate = true
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func showPanelFromMenu() { showPanel() }

    // MARK: - Hotkey

    private func registerHotKey() {
        do {
            hotKey = try HotKey(
                keyCode: Config.hotKeyCode,
                modifiers: Config.hotKeyModifiers
            ) { [weak self] in
                MainActor.assumeIsolated { self?.togglePanel() }
            }
            NSLog("[MessageSearch] registered global hotkey %@ (no Accessibility permission needed)",
                  Config.hotKeyDisplay)
        } catch {
            NSLog("[MessageSearch] HOTKEY FAILED: %@", error.localizedDescription)
            let alert = NSAlert()
            alert.messageText = "Couldn’t register \(Config.hotKeyDisplay)"
            alert.informativeText = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            alert.informativeText += "\n\nYou can still open search from the menu bar icon."
            alert.alertStyle = .warning
            alert.runModal()
        }
    }

    // MARK: - Panel

    private func makePanel() -> SearchPanel {
        let controller = NSHostingController(rootView: SearchView(vm: viewModel, server: server))
        // Makes the hosting controller publish the SwiftUI content's ideal size as its
        // preferredContentSize, which is what NSWindow resizes itself to. Without it the
        // panel would stay at its initial 680x58 as results appear.
        controller.sizingOptions = [.preferredContentSize]
        let p = SearchPanel(contentViewController: controller)
        p.onCancel = { [weak self] in
            MainActor.assumeIsolated { self?.hidePanel() }
        }
        p.onResignKey = { [weak self] in
            // Spotlight-style: dismiss when focus goes elsewhere. Deferred a tick so
            // this doesn't run inside AppKit's resignKey unwinding.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.hidePanel() }
            }
        }
        return p
    }

    private func togglePanel() {
        if let panel, panel.isVisible { hidePanel() } else { showPanel() }
    }

    private func showPanel() {
        let p = panel ?? { let n = makePanel(); panel = n; return n }()

        viewModel.reset()
        viewModel.popupWillShow()
        p.positionOnActiveScreen()

        // An .accessory app must activate for a borderless panel's text field to
        // reliably take first responder.
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
        p.positionOnActiveScreen()

        installKeyMonitorIfNeeded()
    }

    private func hidePanel() {
        guard let panel, panel.isVisible else { return }
        panel.orderOut(nil)
        viewModel.reset()
        // Hand focus back to whatever the user was doing.
        NSApp.hide(nil)
    }

    /// In-process key monitor (permission-free) for keys the SwiftUI text field would
    /// otherwise swallow: ↑/↓ move the selection instead of the insertion point,
    /// Escape dismisses, ⌘W/⌘. also dismiss.
    private func installKeyMonitorIfNeeded() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
          MainActor.assumeIsolated { () -> NSEvent? in
            guard let self, let panel = self.panel, panel.isKeyWindow else { return event }
            switch Int(event.keyCode) {
            case 53:                                        // Escape
                self.hidePanel()
                return nil
            case 125:                                       // Down arrow
                self.viewModel.moveSelection(by: 1)
                return nil
            case 126:                                       // Up arrow
                self.viewModel.moveSelection(by: -1)
                return nil
            case 36, 76:                                    // Return / keypad Enter
                self.viewModel.activateSelection()
                return nil
            default:
                if event.modifierFlags.contains(.command),
                   let chars = event.charactersIgnoringModifiers,
                   chars == "w" || chars == "." {
                    self.hidePanel()
                    return nil
                }
                return event
            }
          }
        }
    }

    // MARK: - Self-test
    //
    // `MessageSearch --self-test "some query"` drives the whole app headlessly and
    // exits non-zero if any step fails. It exists because there is no Accessibility
    // grant available for synthesising a physical keystroke, so this is how the
    // hotkey -> panel -> search -> render -> deep-link-hook chain gets verified.

    static var isSelfTest: Bool { CommandLine.arguments.contains("--self-test") }

    private func runSelfTestIfRequested() {
        guard Self.isSelfTest else { return }
        let args = CommandLine.arguments
        let query = args.firstIndex(of: "--self-test")
            .flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } ?? "dinner plans"
        Task { await selfTest(query: query) }
    }

    private func selfTest(query: String) async {
        var failures: [String] = []
        func check(_ ok: Bool, _ label: String) {
            print(ok ? "PASS  \(label)" : "FAIL  \(label)")
            if !ok { failures.append(label) }
        }

        print("\n===== self-test =====")

        func render(_ name: String) {
            guard let view = panel?.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else { return }
            let out = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("messagesearch-selftest-\(name).png")
            try? png.write(to: out)
            print("      rendered -> \(out.path)")
        }

        // 1. Hotkey: inject the real Carbon kEventHotKeyPressed and see the panel appear.
        //    Done first, while the model is still loading, so the loading indicator gets
        //    exercised too.
        check(hotKey != nil, "global hotkey registered (\(Config.hotKeyDisplay))")
        let status = hotKey?.injectSyntheticPress() ?? -1
        check(status == noErr, "synthetic kEventHotKeyPressed dispatched (OSStatus \(status))")
        try? await Task.sleep(for: .milliseconds(400))
        check(panel?.isVisible == true, "popup panel visible after hotkey")
        check(panel?.isKeyWindow == true, "popup panel is key window (text field can focus)")
        if let p = panel {
            print("      panel frame: \(Int(p.frame.width))x\(Int(p.frame.height)) at "
                  + "(\(Int(p.frame.minX)),\(Int(p.frame.minY)))")
        }
        check((panel?.contentView?.firstResponderIsTextField ?? false), "text field holds first responder")

        // 2. Loading indicator, while the model is still coming up.
        check(!server.state.isReady, "popup opened while server still \(server.state.summary)")
        check((panel?.frame.height ?? 0) > 70, "loading indicator expanded the popup "
              + "(h=\(Int(panel?.frame.height ?? 0)))")
        render("loading")

        // 3. Type the query *now*, while the model is still loading, to prove the
        //    request is deferred rather than lost or 503'd.
        viewModel.query = query
        try? await Task.sleep(for: .milliseconds(600))
        check(viewModel.query == query && viewModel.results.isEmpty && viewModel.errorMessage == nil,
              "query typed during loading is accepted and held (no 503 shown)")

        // 4. Backend readiness.
        let readyDeadline = Date().addingTimeInterval(Config.readinessTimeout)
        while !server.state.isReady, Date() < readyDeadline {
            if case .failed(let m) = server.state { print("server failed: \(m)"); break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        check(server.state.isReady, "server reached status=ready (\(server.state.summary))")

        // 5. The held query should now run by itself.
        let searchDeadline = Date().addingTimeInterval(20)
        while viewModel.results.isEmpty, viewModel.errorMessage == nil, Date() < searchDeadline {
            try? await Task.sleep(for: .milliseconds(150))
        }
        check(viewModel.errorMessage == nil, "search returned without error"
              + (viewModel.errorMessage.map { " (\($0))" } ?? ""))
        check(!viewModel.results.isEmpty, "search for \"\(query)\" returned \(viewModel.results.count) results")

        for (i, r) in viewModel.results.prefix(3).enumerated() {
            print("      [\(i)] \(r.chat_label) | \(r.chat_kind) | \(r.displayDate) "
                  + "| sim \(String(format: "%.3f", r.similarity)) | \(r.snippet)")
        }
        if let first = viewModel.results.first {
            check(!first.chat_label.isEmpty, "chat_label present")
            check(first.chat_kind == "group" || first.chat_kind == "1:1", "chat_kind is group|1:1")
            check(!first.chat_ids.isEmpty, "chat_ids decoded as a JSON array (\(first.chat_ids))")
            check(!first.conversation_key.isEmpty,
                  "conversation_key present (\(first.conversation_key)) — needed for deep links")
            check(!first.snippet.contains("\n"), "snippet is a single line")
            check(first.snippet.count <= Config.snippetLength + 1, "snippet <= \(Config.snippetLength) chars")
        }

        // 6. Panel grew to show results, and renders.
        try? await Task.sleep(for: .milliseconds(500))
        check((panel?.frame.height ?? 0) > 100, "panel grew to fit results (h=\(Int(panel?.frame.height ?? 0)))")
        render("results")

        // 7. Keyboard nav.
        let before = viewModel.selection
        viewModel.moveSelection(by: 1)
        check(viewModel.selection == min(before + 1, max(viewModel.results.count - 1, 0)),
              "down-arrow moved selection (\(before) -> \(viewModel.selection))")
        viewModel.moveSelection(by: -1)
        check(viewModel.selection == before, "up-arrow moved selection back")

        // 7b. Deep links, URL construction only — checked *without* opening anything, so
        //     a self-test run doesn't hijack the screen. `--deeplink-open` below does the
        //     real thing. Both branches of Deeplink.url are exercised with synthetic rows
        //     plus whatever the live query actually returned.
        for r in viewModel.results.prefix(4) {
            switch Deeplink.url(for: r) {
            case .success(let url):
                let wanted = r.isGroup ? "sms://open?groupid=" : "imessage://"
                check(url.absoluteString.hasPrefix(wanted),
                      "deep link for \(r.chat_kind) uses \(wanted) (\(url.absoluteString))")
            case .failure(let f):
                check(false, "deep link for \(r.chat_kind) “\(r.chat_label)”: "
                      + (f.errorDescription ?? "?"))
            }
        }
        check(Deeplink.url(for: Self.fakeResult(kind: "1:1", key: "+15551234567"))
                .urlString == "imessage://+15551234567", "1:1 URL shape")
        check(Deeplink.url(for: Self.fakeResult(kind: "group", key: "chat123456789012345"))
                .urlString == "sms://open?groupid=chat123456789012345", "group URL shape")
        check(Deeplink.url(for: Self.fakeResult(kind: "1:1", key: "someone@icloud.com"))
                .urlString == "imessage://someone@icloud.com", "1:1 e-mail handle URL shape")
        check(Deeplink.url(for: Self.fakeResult(kind: "1:1", key: "", participants: ["+15550001111"]))
                .urlString == "imessage://+15550001111", "blank key falls back to participants[0]")
        check(Deeplink.url(for: Self.fakeResult(kind: "group", key: "__chat_99")).urlString == nil,
              "unaddressable synthetic key is refused, not opened")
        check(Deeplink.url(for: Self.fakeResult(kind: "group", key: "a b&c=d"))
                .urlString == "sms://open?groupid=a%20b%26c%3Dd",
              "hostile group identifier is escaped, not injected")

        // 7c. Message-level linking. A GUID Messages couldn't resolve must be dropped
        //     here rather than sent — an unresolvable `message-guid` makes the whole URL
        //     a silent no-op (Deeplink.swift) — which is why the shape check is strict.
        //     And `resolve` must prefer message-level while leaving `url(for:)`, the
        //     thread-level fallback, byte-identical to what it always returned.
        let anchorGUID = "23A4B265-2BB5-4CAB-A2CF-07FE3FE05685"
        let anchored = Self.fakeResult(kind: "group", key: "chat123456789012345",
                                       anchorGUID: anchorGUID)
        check(Deeplink.messageURL(for: anchored)?.absoluteString
                == "sms://open?message-guid=\(anchorGUID)",
              "anchor GUID becomes a message-level URL")
        check(Deeplink.url(for: anchored).urlString == "sms://open?groupid=chat123456789012345",
              "anchor GUID leaves the thread-level fallback URL untouched")
        let picked = Deeplink.resolve(anchored)
        check(picked.isMessageLevel
                && picked.result.urlString == "sms://open?message-guid=\(anchorGUID)",
              "resolve() prefers the message-level URL when a GUID is present")
        let unanchored = Deeplink.resolve(Self.fakeResult(kind: "1:1", key: "+15551234567"))
        check(!unanchored.isMessageLevel && unanchored.result.urlString == "imessage://+15551234567",
              "resolve() falls back to thread-level with no GUID")
        // A row too broken to address thread-level is still openable by GUID.
        let keylessButAnchored = Deeplink.resolve(
            Self.fakeResult(kind: "group", key: "__chat_99", anchorGUID: anchorGUID))
        check(keylessButAnchored.isMessageLevel,
              "unaddressable conversation_key is not fatal when a GUID is present")
        check(Deeplink.messageURL(for: Self.fakeResult(kind: "1:1", key: "+15551234567")) == nil,
              "no anchor GUID -> no message-level URL")
        for bad in ["", "not-a-guid", "23a4b265-2bb5-4cab-a2cf-07fe3fe05685",
                    "\(anchorGUID)&groupid=x", " 23A4B265-2BB5-4CAB-A2CF-07FE3FE0568"] {
            check(Deeplink.messageURL(for: Self.fakeResult(kind: "1:1", key: "+15551234567",
                                                           anchorGUID: bad)) == nil,
                  "malformed anchor GUID “\(bad)” is refused, not escaped and sent")
        }
        // Whatever the live query returned: if the server resolved anchors at all, they
        // must be well-formed enough to survive messageURL(for:).
        let withGUID = viewModel.results.prefix(4).filter { $0.anchor_guid != nil }
        if withGUID.isEmpty {
            check(true, "server sent no anchor_guid (thread-level fallback path — "
                  + "is data/chat_copy.db present?)")
        } else {
            check(withGUID.allSatisfy { Deeplink.messageURL(for: $0) != nil },
                  "all \(withGUID.count) live anchor_guid values form message-level URLs")
        }

        // 8. Clearing the query empties the results (the "nothing typed" state).
        viewModel.query = ""
        try? await Task.sleep(for: .milliseconds(400))
        check(viewModel.results.isEmpty && !viewModel.hasSearched,
              "clearing the query resets to the empty state")

        // 9. Escape. The Escape key routes to NSResponder.cancelOperation, which
        //    SearchPanel overrides.
        panel?.cancelOperation(nil)
        try? await Task.sleep(for: .milliseconds(300))
        check(panel?.isVisible == false, "Escape (cancelOperation) hid the panel")

        // 10. Losing focus hides it. Making another window key is exactly what happens
        //     when the user clicks a different app.
        showPanel()
        try? await Task.sleep(for: .milliseconds(300))
        check(panel?.isVisible == true, "panel reopened for the focus-loss check")
        let decoy = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                             styleMask: [.titled], backing: .buffered, defer: false)
        decoy.makeKeyAndOrderFront(nil)
        try? await Task.sleep(for: .milliseconds(500))
        check(panel?.isVisible == false, "panel hid when it lost key focus")
        decoy.close()

        print("===== \(failures.isEmpty ? "ALL PASS" : "\(failures.count) FAILURE(S): \(failures.joined(separator: "; "))") =====\n")

        // 11. Clean quit -> child server must die.
        NSApp.terminate(nil)
        exit(failures.isEmpty ? 0 : 1)
    }

    /// Stand-in for a `SearchResult` decoded off the wire, for the URL-shape checks.
    private static func fakeResult(kind: String, key: String,
                                  participants: [String] = [],
                                  anchorGUID: String? = nil) -> SearchResult {
        SearchResult(chunk_id: -1, similarity: 0, chat_label: "test", chat_kind: kind,
                     chat_ids: [], conversation_key: key, participants: participants,
                     start_local: "2026-01-01 00:00:00", end_local: "2026-01-01 00:00:01",
                     n_messages: 1, text: "Me: hi", anchor_guid: anchorGUID)
    }

    // MARK: - Deep-link smoke run
    //
    // `MessageSearch --deeplink-open <group|1:1|any> "<query>"` boots the app headlessly,
    // runs one filtered search, and fires `SearchViewModel.activate` on the top hit —
    // byte for byte the code path a mouse click on a result row runs. It exists because
    // synthesising a real click needs an Accessibility grant this project doesn't ask
    // for, and it's how the "did it land on the right thread?" claim in README_APP.md §4
    // was actually verified. It really does bring Messages to the front, so it is not
    // part of `--self-test`.

    static var isDeeplinkOpen: Bool { CommandLine.arguments.contains("--deeplink-open") }

    private func runDeeplinkOpenIfRequested() {
        guard Self.isDeeplinkOpen, let i = CommandLine.arguments.firstIndex(of: "--deeplink-open")
        else { return }
        let args = CommandLine.arguments
        let kind = args.indices.contains(i + 1) ? args[i + 1] : "any"
        let query = args.indices.contains(i + 2) ? args[i + 2] : "dinner plans"
        Task { await deeplinkOpen(kind: kind, query: query) }
    }

    private func deeplinkOpen(kind: String, query: String) async {
        let deadline = Date().addingTimeInterval(Config.readinessTimeout)
        while !server.state.isReady, Date() < deadline {
            if case .failed(let m) = server.state { print("SERVER-FAILED \(m)"); exit(3) }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard server.state.isReady else { print("SERVER-TIMEOUT"); exit(3) }

        let hits: [SearchResult]
        do {
            hits = try await SearchClient().search(
                q: query, k: 5, chatKind: (kind == "any") ? nil : kind)
        } catch {
            print("SEARCH-FAILED \(error)")
            exit(3)
        }
        guard let top = hits.first else { print("NO-RESULTS for \(kind) / \(query)"); exit(2) }

        let picked = Deeplink.resolve(top)
        print("TARGET kind=\(top.chat_kind) label=\(top.chat_label) "
              + "key=\(top.conversation_key) chat_ids=\(top.chat_ids)")
        print("URL    \(picked.result.urlString ?? "<refused>") "
              + "[\(picked.isMessageLevel ? "message-level" : "thread-level")]")
        print("THREAD \(Deeplink.url(for: top).urlString ?? "<refused>")  (fallback)")
        print("ANCHOR \(top.anchor_guid ?? "<none>")")
        print("MATCH  \(top.snippet)")

        viewModel.activate(top)                     // == the click path
        try? await Task.sleep(for: .seconds(7))     // leave Messages on screen to inspect
        print("RESULT \(viewModel.deeplinkError.map { "ERROR " + $0 } ?? "opened, no error")")

        NSApp.terminate(nil)
        exit(viewModel.deeplinkError == nil ? 0 : 1)
    }
}

private extension Result where Success == URL, Failure == Deeplink.Failure {
    /// The built URL, or `nil` if construction was refused — keeps the checks terse.
    var urlString: String? {
        if case .success(let u) = self { return u.absoluteString }
        return nil
    }
}

private extension NSView {
    /// Walks the responder chain to confirm the SwiftUI TextField's field editor
    /// actually took first responder.
    var firstResponderIsTextField: Bool {
        guard let responder = window?.firstResponder else { return false }
        if responder is NSTextView { return true }               // field editor
        if let v = responder as? NSView, v.isDescendant(of: self) { return true }
        return false
    }
}
