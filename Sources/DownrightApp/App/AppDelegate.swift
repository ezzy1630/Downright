import AppKit
import drdownright
import MarkdownCore
import MarkdownRender

enum DocumentOpenDisposition {
    /// Join the active document window's native tab group when one exists.
    case tab
    /// Keep the document in a separate window.
    case window
}

/// Whether two URLs name the same file.
///
/// A case-sensitive path comparison is wrong on the case-insensitive volumes
/// most Macs use: `README.md` and `readme.md` are one file, and opening both
/// gives two buffers writing over each other.  Ask the file system for identity
/// when it can answer, and fold case when it cannot.
enum FileIdentity {
    static func sameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        let left = lhs.resolvingSymlinksInPath().standardizedFileURL
        let right = rhs.resolvingSymlinksInPath().standardizedFileURL
        if let a = identifier(of: left), let b = identifier(of: right) {
            return a.isEqual(b)
        }
        return left.path.compare(right.path, options: .caseInsensitive) == .orderedSame
    }

    /// Inode identity, available only for a file that exists right now.
    private static func identifier(of url: URL) -> (any NSObjectProtocol)? {
        try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
    }
}

/// The bundled tour.
///
/// Opening it must not touch the reader's own files, so the bundle copy is
/// materialised in a temporary folder and opened from there: the tour stays
/// editable — poking at it is half the point — and nothing lands on disk that
/// the reader has to clean up.
enum WelcomeDocument {
    static var materializedURL: URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("Downright Tour", isDirectory: true)
            .appendingPathComponent("Welcome to Downright.md")
    }

    static func isTour(_ url: URL) -> Bool { FileIdentity.sameFile(url, materializedURL) }

    static var bundled: URL? {
        L10n.localizedWelcomeTourURL()
    }

    static var isAvailable: Bool { bundled != nil }

    static func materialize() throws -> URL {
        guard let bundled else {
            throw CocoaError(.fileNoSuchFile)
        }
        let manager = FileManager.default
        let copy = materializedURL
        let folder = copy.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        // A fresh copy every time: the tour should read the same on the second
        // visit as on the first, whatever the reader typed into it. Render
        // shortcut tokens at open time so customized bindings stay truthful.
        try? manager.removeItem(at: copy)
        let source = try String(contentsOf: bundled, encoding: .utf8)
        let rendered = try WelcomeTour.render(source)
        try rendered.write(to: copy, atomically: true, encoding: .utf8)
        return copy
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var windowControllers: [DocumentWindowController] = []
    private var preferencesWindow: NSWindowController?
    private var startWindow: StartWindowController?
    private var setupWindow: SetupWindowController?
    private lazy var starPrompt = StarPromptCoordinator(
        usage: Preferences.shared.values.starPrompt,
        save: { usage in Preferences.shared.update { $0.starPrompt = usage } },
        document: { [weak self] in
            self?.windowControllers.first { $0.window === NSApp.keyWindow }
        },
        openRepository: { [weak self] in self?.openProjectPage(nil) }
    )
    private var whatsNewWindow: WhatsNewWindowController?
    private lazy var whatsNew = WhatsNewCoordinator(
        preferences: .shared,
        window: { [weak self] in self?.windowForWhatsNewNotice },
        showChanges: { [weak self] previous in self?.showWhatsNew(since: previous) }
    )
    private let servicesProvider = DownrightServicesProvider()
    /// Set by `down --edit`; applies to the documents opened in this launch only.
    private var launchMode: RenderMode?
    /// Set by `down --line`; applies to command-line documents in this launch only.
    private var launchLine: Int?
    /// Set by `down --review`; applies to command-line documents in this launch only.
    private var launchReview = false
    /// Debug-only `--downright-demo-update`: show the "Update Now" pill with
    /// synthetic metadata so the update surface can be worked on directly.
    private var launchDemoUpdate = false
    /// Launch Services can deliver an open request between NSApplication's
    /// will-finish and did-finish callbacks. Keep that request alive until the
    /// app has installed its menus, preferences, and first-run surfaces rather
    /// than letting a cold "Open With" silently fall through.
    private var hasFinishedLaunching = false
    private var terminationSignal: TerminationSignal?
    private var isConfirmingTermination = false
    private var pendingOpenURLs: [URL] = []
    private var nextDocumentLinkOpen = ContinuousClock.now
    private var appearanceObservation: NSKeyValueObservation?
    private var warningWindowObserver: NSObjectProtocol?
    private var lastAppliedLanguage: AppLanguage = Preferences.shared.values.language
    private static let systemThemeChanged = Notification.Name("AppleInterfaceThemeChangedNotification")

    // MARK: - Lifecycle

    func applicationWillFinishLaunching(_ notification: Notification) {
        hasFinishedLaunching = false
        reportUnavailableStorage(AppPaths.prepareAll())
        // Counted before anything can read it, so first-run affordances all
        // agree about which launch this is.
        Preferences.shared.update { $0.launchCount += 1 }
        parseLaunchArguments()
        NSApp.mainMenu = MainMenu.build()
        applySelectedTheme()
        IntegrationRegistry.shared.openHandler = { [weak self] url in
            _ = self?.open(url)
        }
        NSRegisterServicesProvider(servicesProvider, "Downright")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Start the Sparkle updater after launch, as the spec requires.  Dev
        // bundles without the Sparkle Info.plist block make this a no-op.
        UpdateCoordinator.shared.start()
#if DEBUG
        if launchDemoUpdate {
            // Deliberately after the first window is up: the pill's arrival
            // emphasis is defined as "landed while the reader was here", so
            // firing it before there is a window to land in would only ever
            // exercise the silent path.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                MainActor.assumeIsolated {
                    UpdateCoordinator.shared.presentDemoUpdateForDebugging()
                }
            }
        }
#endif
        NotificationCenter.default.addObserver(
            self, selector: #selector(preferencesDidChange),
            name: Preferences.didChange, object: nil
        )
        // "Follow system appearance" has to mean *while running*, not "at the
        // next launch".  Nothing else watches the system flipping to Dark.
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.applySelectedTheme() }
        }
        // `NSApp.effectiveAppearance` can lag while a document window still
        // carries the old explicit appearance. The distributed system event is
        // the authoritative edge when macOS changes Light/Dark mode.
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(systemAppearanceDidChange(_:)),
            name: Self.systemThemeChanged,
            object: nil
        )
        Preferences.shared.onLoadFault = { [weak self] load in
            guard case .recovered(let backup) = load else { return }
            self?.reportSettingsRecovery(backup: backup)
        }
        Preferences.shared.onPersistenceFailure = { [weak self] error in
            DispatchQueue.main.async {
                self?.reportSettingsWriteFailure(error)
            }
        }
        // A launch-time fault can be queued before any application window is
        // visible. Retry when the first window appears instead of leaving the
        // warning stranded in memory.
        warningWindowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.flushWarnings() }
        }
        // The store refuses to overwrite a file it could not read, so the user
        // is the only one who can fix it — which means they have to be told.
        KeybindingStore.shared.onLoadFailure = { [weak self] error in
            self?.reportKeybindingsLoadFailure(error)
        }
        // History pruning at launch rather than on a timer: it touches the disk
        // and there is no reason to do it while the user is reading (§8.3).
        SnapshotStore.shared.schedulePrune()

        hasFinishedLaunching = true
        starPrompt.start()
        whatsNew.start()

        let launchedForDocumentLink = !pendingOpenURLs.isEmpty
            && pendingOpenURLs.allSatisfy { $0.scheme?.lowercased() == DocumentLink.scheme }
        // The one-time setup panel: where the download-and-drag user gets their
        // file association, their Quick Look extensions, and `down`.  It never
        // appears when there is nothing left to do.
        let showingSetup = !launchedForDocumentLink && presentSetupIfNeeded()

        defer {
            terminationSignal = TerminationSignal { [weak self] in
                guard let self, !self.isConfirmingTermination else { return }
                NSApp.terminate(nil)
            }
            flushWarnings()
            // Restored documents and the start window each order themselves
            // front as they appear, so the panel is re-raised once the rest of
            // the launch has settled rather than when it was created.
            if showingSetup { setupWindow?.window?.makeKeyAndOrderFront(nil) }
        }
        // A link that opened nothing leaves an ordinary launch, so the reader
        // never ends up with Downright running and no window.
        if drainPendingOpenURLs() { return }
        guard windowControllers.isEmpty else { return }
        // Paths on the command line, for running straight out of `.build`
        // during development.  Launch Services never routes these through
        // `application(_:open:)`, so without this the binary silently falls
        // through to the open panel.
        if openCommandLineFiles() { return }
        if Preferences.shared.values.restoreSession, restoreSession() { return }
        showStartWindow()
    }

    @discardableResult
    private func openCommandLineFiles() -> Bool {
        var opened = 0
        let arguments = Array(ProcessInfo.processInfo.arguments.dropFirst())
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            // `-NSDocumentRevisionsDebugMode YES` and friends arrive here too.
            if argument.hasPrefix("-") {
                if argument == "--mode" || argument == "--downright-line" {
                    index += 2
                } else {
                    index += 1
                }
                continue
            }
            let url = URL(fileURLWithPath: argument).standardizedFileURL
            guard FileManager.default.fileExists(atPath: url.path) else {
                index += 1
                continue
            }
            if open(url, mode: launchMode, line: launchLine, review: launchReview) != nil { opened += 1 }
            index += 1
        }
        return opened > 0
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows && windowControllers.isEmpty { showStartWindow() }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        starPrompt.stop()
        whatsNew.stop()
        if let warningWindowObserver {
            NotificationCenter.default.removeObserver(warningWindowObserver)
            self.warningWindowObserver = nil
        }
        DistributedNotificationCenter.default().removeObserver(
            self, name: Self.systemThemeChanged, object: nil
        )
        NSUnregisterServicesProvider("Downright")
        saveSession()
        for controller in windowControllers { controller.documentWillClose() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isConfirmingTermination else { return .terminateCancel }
        isConfirmingTermination = true
        defer { isConfirmingTermination = false }
        let watchdog = terminationSignal?.watchdog
        // One policy for unsaved work: ask.  Quitting used to write every dirty
        // buffer to disk without a word while closing a window offered
        // Save / Discard / Cancel — the same intent with opposite consequences,
        // and the silent one commits edits to a file an agent may also be
        // writing.  A failed save still cancels termination, or macOS tears the
        // process down after the alert and the buffer is lost.
        for controller in windowControllers where controller.markdownDocument.isDirty {
            controller.window?.makeKeyAndOrderFront(nil)
            guard controller.confirmPendingChangesBeforeClose(
                markDiscardForWindowClose: true,
                presentPrompt: { alert in
                    watchdog?.withQuitPrompt { alert.runModal() } ?? alert.runModal()
                }
            ) else {
                // A Discard answered during this cancelled attempt keeps
                // holding: the buffer it refused is still on screen, and only
                // fresh work (the next edit) re-arms implicit saves.
                watchdog?.quitWasCancelled()
                return .terminateCancel
            }
        }
        watchdog?.protectQuit()
        return .terminateNow
    }

    private func parseLaunchArguments() {
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--mode"), index + 1 < arguments.count {
            launchMode = RenderMode(rawValue: arguments[index + 1])
        }
        if let index = arguments.firstIndex(of: "--downright-line"), index + 1 < arguments.count {
            launchLine = Int(arguments[index + 1])
        }
        launchReview = arguments.contains("--downright-review")
        launchDemoUpdate = arguments.contains("--downright-demo-update")
    }

    // MARK: - Opening

    private func openDeliveredURL(_ url: URL) {
        if url.isFileURL {
            open(url)
        } else if url.scheme?.lowercased() == DocumentLink.scheme {
            openDocumentLink(url)
        } else if let request = CommandLineOpenRequest.receive(url) {
            openFromCommandLine(request)
        }
    }

    private func openDocumentLink(_ url: URL) {
        // Charge failed attempts too. A sender cannot queue a burst of file
        // reads, transient windows, or system file access requests.
        let now = ContinuousClock.now
        guard now >= nextDocumentLinkOpen else { return }
        nextDocumentLinkOpen = now.advanced(by: .seconds(2))
        guard let link = DocumentLink(url: url), let file = link.openLocalFile() else {
            reportDocumentLinkFailure()
            return
        }
        openHandoff(file.url, edit: link.review, line: link.line, review: link.review, linkFile: file)
    }

    private func reportDocumentLinkFailure() {
        guard NSApp.isActive else { return }
        (activeDocumentWindow?.windowController as? DocumentWindowController)?
            .announceTransientStatus(L10n.tr("Couldn’t open document link"))
    }

    private func openFromCommandLine(_ request: CommandLineOpenRequest) {
        for url in request.urls {
            guard (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]))?
                .isRegularFile == true else { continue }
            openHandoff(url, edit: request.edit, line: request.line, review: request.review)
        }
    }

    private func openHandoff(_ url: URL, edit: Bool, line: Int?, review: Bool, linkFile: LocalLinkFile? = nil) {
        let mode: RenderMode? = edit ? .live : nil
        let origin: StarPromptUsage.OpenOrigin = linkFile == nil ? .user : .externalLink
        guard let destination = open(url, mode: mode, origin: origin, linkFile: linkFile) else { return }
        if let mode, destination.mode != mode { destination.applyMode(mode) }
        destination.applyCommandLineOpen(line: line, review: review, localReviewOnly: linkFile != nil)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        var hasLink = !hasFinishedLaunching
            && pendingOpenURLs.contains { $0.scheme?.lowercased() == DocumentLink.scheme }
        for url in urls {
            if url.scheme?.lowercased() == DocumentLink.scheme {
                guard !hasLink else { continue }
                hasLink = true
            }
            if hasFinishedLaunching {
                openDeliveredURL(url)
            } else {
                pendingOpenURLs.append(url)
            }
        }
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        guard hasFinishedLaunching else {
            pendingOpenURLs.append(URL(fileURLWithPath: filename))
            return true
        }
        return open(URL(fileURLWithPath: filename)) != nil
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        let urls = filenames.map(URL.init(fileURLWithPath:))
        guard hasFinishedLaunching else {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }
        for url in urls { open(url) }
    }

    @discardableResult
    private func drainPendingOpenURLs() -> Bool {
        guard !pendingOpenURLs.isEmpty else { return false }
        let urls = pendingOpenURLs
        pendingOpenURLs.removeAll(keepingCapacity: true)
        for url in urls { openDeliveredURL(url) }
        return urls.contains(where: \.isFileURL) || !windowControllers.isEmpty
    }

    @discardableResult
    func open(
        _ url: URL,
        mode: RenderMode? = nil,
        line: Int? = nil,
        review: Bool = false,
        disposition: DocumentOpenDisposition = .tab,
        tabbingWith explicitHost: NSWindow? = nil,
        origin: StarPromptUsage.OpenOrigin = .user,
        linkFile: LocalLinkFile? = nil
    ) -> DocumentWindowController? {
        // One window per file: reopening a file you already have open should
        // raise it, not give you two buffers over the same bytes.
        if let existing = focusOpenDocument(at: url) {
            existing.applyCommandLineOpen(line: line, review: review)
            return existing
        }

        let tabHost: NSWindow? = switch disposition {
        case .tab:
            explicitHost ?? activeDocumentWindow
        case .window:
            nil
        }
        let controller = DocumentWindowController()
        do {
            try controller.open(
                url, mode: mode ?? launchMode ?? Preferences.shared.values.defaultMode,
                linkData: linkFile?.readData()
            )
        } catch {
            if linkFile != nil {
                reportDocumentLinkFailure()
                return nil
            }
            presentOpenFailure(error, url: url)
            // Keep or restore the start window when nothing else is open, including
            // race-deleted recent files clicked while the start window was still up.
            if windowControllers.isEmpty { showStartWindow() }
            return nil
        }
        adopt(controller)
        let parsed = controller.markdownDocument.currentParse()
        // Keep the importer's bounded large-file path. Ordinary documents can
        // index the same immutable snapshot the editor just opened.
        let openedURL = controller.markdownDocument.url ?? url
        let byteCount = try? openedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
        let canReuse = SpotlightMetadataImporter.accepts(url)
            && byteCount.map { $0 <= 2 * 1024 * 1024 } == true
        let metadata = canReuse ? SpotlightMetadataImporter.metadata(for: parsed, url: url) : nil
        SpotlightIndexer.indexOpenedDocument(at: url, metadata: metadata)
        dismissStartWindow()
        controller.showWindow(nil)
        if let tabHost, let window = controller.window, tabHost !== window {
            tabHost.addTabbedWindow(window, ordered: .above)
        }
        controller.window?.makeKeyAndOrderFront(nil)
        controller.applyCommandLineOpen(line: line, review: review)
        starPrompt.recordOpen(origin: WelcomeDocument.isTour(openedURL) ? .tour : origin)
        return controller
    }

    private func focusOpenDocument(at url: URL) -> DocumentWindowController? {
        guard let existing = windowControllers.first(where: {
            guard let open = $0.markdownDocument.url else { return false }
            return FileIdentity.sameFile(open, url)
        }) else { return nil }
        existing.showWindow(nil)
        if let window = existing.window {
            window.tabGroup?.selectedWindow = window
            window.makeKeyAndOrderFront(nil)
        }
        dismissStartWindow()
        return existing
    }

    private func documentWindow(owning window: NSWindow) -> NSWindow? {
        var candidate: NSWindow? = window
        while let current = candidate {
            if windowControllers.contains(where: { $0.window === current }) {
                return current
            }
            candidate = current.parent
        }
        return nil
    }

    private var activeDocumentWindow: NSWindow? {
        if let key = NSApp.keyWindow, let document = documentWindow(owning: key) {
            return document
        }
        return windowControllers.compactMap(\.window).last(where: \.isVisible)
    }

    func adopt(_ controller: DocumentWindowController) {
        windowControllers.append(controller)
        controller.focusOpenDocument = { [weak self] url in
            self?.focusOpenDocument(at: url)
        }
        controller.onDocumentOpen = { [weak self, weak controller] in
            guard let url = controller?.markdownDocument.url else { return }
            self?.starPrompt.recordOpen(origin: WelcomeDocument.isTour(url) ? .tour : .user)
        }
        controller.onClose = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.windowControllers.removeAll { $0 === controller }
            self.scheduleSessionSave()
            guard self.windowControllers.isEmpty else { return }
            switch Preferences.shared.values.lastDocumentCloseBehavior {
            case .showStartWindow: self.showStartWindow()
            case .quit: NSApp.terminate(nil)
            case .doNothing: break
            }
        }
    }

    private func presentOpenFailure(_ error: Error, url: URL) {
        let alert = NSAlert()
        alert.messageText = L10n.tr("Couldn't open %@", url.lastPathComponent)
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.runModal()
    }

    func showOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = DocumentTypes.contentTypes
        panel.message = L10n.tr("Open a Markdown document")
        guard panel.runModal() == .OK else {
            startWindow?.window?.makeKeyAndOrderFront(nil)
            return
        }
        for url in panel.urls { open(url) }
    }

    private func showStartWindow() {
        let recents = DocumentStateStore.shared.recents(limit: StartWindowController.recentDisplayLimit)
        if let startWindow {
            startWindow.reloadRecents(recents)
            startWindow.window?.alphaValue = 1
            startWindow.showWindow(nil)
            startWindow.window?.makeKeyAndOrderFront(nil)
            return
        }
        let controller = StartWindowController(recents: recents, guide: guideOffer(recents: recents))
        controller.onOpen = { [weak self] url in self?.open(url) }
        controller.onOpenPanel = { [weak self] in self?.showOpenPanel() }
        controller.onNew = { [weak self] in self?.newDocument() }
        controller.onOpenGuide = { [weak self] in self?.openWelcomeDocument() }
        controller.onClearRecents = { [weak self] in self?.clearRecentDocuments(nil) }
        controller.onRemoveRecent = { [weak self] path in self?.removeRecentDocument(path) }
        startWindow = controller
        controller.showWindow(nil)
    }

    /// The launch after which the start window stops offering the tour.
    ///
    /// A "Take the Tour" button that never leaves is a standing admission that
    /// the app needs explaining, and it costs a slot on the one screen where
    /// the user is trying to get to their work.  Three launches is enough to
    /// have noticed it and declined; after that it lives in Help, where an app
    /// keeps the things you go looking for.
    static let tourRetirementLaunch = 3

    /// Taken once retires it immediately; three launches retires it regardless.
    static func shouldOfferTour(hasTakenTour: Bool, launchCount: Int) -> Bool {
        !hasTakenTour && launchCount <= tourRetirementLaunch
    }

    /// A first launch — no settings file and nothing opened before — is the one
    /// moment the tour is more useful than the open panel, so it leads there.
    /// Then it steps back to a quiet third action, then it goes away.
    private func guideOffer(recents: [RecentDocument]) -> StartGuideOffer {
        guard WelcomeDocument.isAvailable else { return .unavailable }
        let values = Preferences.shared.values
        guard Self.shouldOfferTour(
            hasTakenTour: values.hasTakenTour, launchCount: values.launchCount
        ) else { return .unavailable }
        return Preferences.shared.isFirstRun && recents.isEmpty ? .primary : .secondary
    }

    /// Help → Take the Tour.  The same document the start window offers, minus
    /// the deadline: this one is always available.
    @objc func takeTour(_ sender: Any?) {
        openWelcomeDocument()
    }

    func openWelcomeDocument() {
        // Recorded on the way in, not on completion: there is no "finished the
        // tour" event, and having opened it once is the signal that matters.
        Preferences.shared.update { $0.hasTakenTour = true }
        do {
            open(try WelcomeDocument.materialize(), mode: .live, origin: .tour)
        } catch {
            warn(
                L10n.tr("Couldn't open the tour"),
                L10n.tr("The welcome document couldn't be prepared. %@", error.localizedDescription)
            )
            startWindow?.window?.makeKeyAndOrderFront(nil)
            flushWarnings()
        }
    }

    /// Help → What's New, and the notice after an update.  Without a version
    /// to count from, it shows what the running one changed.
    private func showWhatsNew(since previous: String?) {
        guard let notes = WhatsNew.bundled else { return }
        whatsNewWindow?.close()
        let controller = WhatsNewWindowController(
            notes: notes, running: WhatsNew.runningVersion, since: previous
        )
        whatsNewWindow = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// The window the notice may appear over: the start window, or a document
    /// with nothing else asking for attention in the same corner.
    private var windowForWhatsNewNotice: NSWindow? {
        if let window = startWindow?.window, window.isKeyWindow { return window }
        guard let controller = windowControllers.first(where: { $0.window?.isKeyWindow == true }),
              !controller.isFocusModeEnabled, controller.findBar == nil, controller.conflictBar == nil,
              controller.changeSummaryBar == nil, controller.inspectorHost?.selectedSection == nil,
              controller.documentPanes.allSatisfy({ !$0.textView.hasMarkedText() })
        else { return nil }
        return controller.window
    }

    // MARK: - System integration (§10)

    /// Shows the first-run setup panel, once.
    ///
    /// Skipped entirely when every step is already done — someone who installed
    /// with `Scripts/install.sh` has a registered app, a default handler, and
    /// `down` on their PATH, and interrupting them to say so would be the
    /// panel's only contribution.
    /// Returns whether the panel was put on screen.
    @discardableResult
    private func presentSetupIfNeeded() -> Bool {
        guard !Preferences.shared.values.hasAnsweredSetup else {
            refreshSystemRegistrationIfMoved()
            return false
        }
        guard let controller = SetupWindowController.makeIfNeeded() else {
            Preferences.shared.update { $0.hasAnsweredSetup = true }
            refreshSystemRegistrationIfMoved()
            return false
        }
        setupWindow = controller
        controller.onFinish = { [weak self] in
            self?.setupWindow = nil
            self?.noteSystemRegistration()
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        return true
    }

    /// LaunchServices and `pluginkit` both record an absolute path, so moving
    /// or renaming the app leaves them pointing at nothing.  The symptom is
    /// Quick Look quietly dropping back to plain text weeks after a setup that
    /// did work, which is close to undiagnosable from the user's side.
    ///
    /// Gated on the path actually having changed: an ordinary launch should not
    /// be paying for four subprocesses.
    private func refreshSystemRegistrationIfMoved() {
        let current = Bundle.main.bundleURL.path
        guard Preferences.shared.values.lastRegisteredBundlePath != current,
              SystemIntegration.quickLookExtensionsAreBundled,
              SystemIntegration.isPermanentlyInstalled
        else { return }
        // No cache reset here — that discards every thumbnail on the system and
        // is only worth it the once, when the icons first appear.
        SystemIntegration.registerWithSystem(resetThumbnailCache: false) { _ in }
        noteSystemRegistration()
    }

    private func noteSystemRegistration() {
        let path = Bundle.main.bundleURL.path
        Preferences.shared.update { $0.lastRegisteredBundlePath = path }
    }

    /// Fades the start window out in parallel with the document content fade-up.
    private func dismissStartWindow() {
        guard let controller = startWindow else { return }
        startWindow = nil
        let animated = !StyleSheet.current.reduceMotion
        controller.dismiss(animated: animated)
    }

    // MARK: - Session restore (§9.3)

    private struct SessionWindow: Codable {
        var path: String
        var frame: String
        var mode: String
        var tabGroup: Int?
        var tabOrder: Int?
        var selectedTab: Bool?
        var fullScreen: Bool?
    }

    private func saveSession() {
        var groupIDs: [ObjectIdentifier: Int] = [:]
        var nextGroupID = 0
        let windows = windowControllers.compactMap { controller -> SessionWindow? in
            guard let url = controller.markdownDocument.url, let frame = controller.window?.frame else { return nil }
            let groupID: Int?
            let tabOrder: Int?
            let selected: Bool?
            if let group = controller.window?.tabGroup {
                let identity = ObjectIdentifier(group)
                if groupIDs[identity] == nil {
                    groupIDs[identity] = nextGroupID
                    nextGroupID += 1
                }
                groupID = groupIDs[identity]
                tabOrder = controller.window.flatMap { group.windows.firstIndex(of: $0) }
                selected = group.selectedWindow === controller.window
            } else {
                groupID = nil
                tabOrder = nil
                selected = nil
            }
            return SessionWindow(
                path: url.path,
                frame: NSStringFromRect(frame),
                mode: controller.mode.rawValue,
                tabGroup: groupID,
                tabOrder: tabOrder,
                selectedTab: selected,
                fullScreen: controller.window?.styleMask.contains(.fullScreen)
            )
        }
        guard let data = try? JSONEncoder().encode(windows) else { return }
        try? data.write(to: AppPaths.sessionFile, options: .atomic)
    }

    /// Every window reopens with its mode, zoom level, scroll position, fold
    /// state, and sidebar state (§9.3) — the per-document parts come back from
    /// `DocumentStateStore`, so only the window geometry lives in the session.
    /// Closing several windows in a row rewrites the whole session file each
    /// time; coalesce to one write once the burst settles.
    private var sessionSaveWorkItem: DispatchWorkItem?

    private func scheduleSessionSave() {
        sessionSaveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.sessionSaveWorkItem = nil
            self?.saveSession()
        }
        sessionSaveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    @discardableResult
    private func restoreSession() -> Bool {
        guard let windows = SavedFile.readOrMoveAside(AppPaths.sessionFile, decode: {
            try JSONDecoder().decode([SessionWindow].self, from: $0)
        }), !windows.isEmpty else { return false }

        var restored = 0
        var missing: [String] = []
        var groupHosts: [Int: NSWindow] = [:]
        var selectedWindows: [NSWindow] = []
        let ordered = windows.sorted {
            if $0.tabGroup != $1.tabGroup {
                return ($0.tabGroup ?? Int.max) < ($1.tabGroup ?? Int.max)
            }
            return ($0.tabOrder ?? 0) < ($1.tabOrder ?? 0)
        }
        for entry in ordered {
            let url = URL(fileURLWithPath: entry.path)
            guard FileManager.default.fileExists(atPath: url.path) else {
                missing.append(url.lastPathComponent)
                continue
            }
            let host = entry.tabGroup.flatMap { groupHosts[$0] }
            guard let controller = open(
                url,
                mode: RenderMode(rawValue: entry.mode),
                disposition: host == nil ? .window : .tab,
                tabbingWith: host,
                origin: .restoration
            ) else { continue }
            if let frame = AppDelegate.reachableFrame(NSRectFromString(entry.frame)) {
                controller.window?.setFrame(frame, display: true)
            }
            if entry.fullScreen == true, let restoredWindow = controller.window {
                DispatchQueue.main.async { restoredWindow.toggleFullScreen(nil) }
            }
            // Each tab goes in right after its host, so the host is the last one.
            if let group = entry.tabGroup, let window = controller.window {
                groupHosts[group] = window
            }
            if entry.selectedTab == true, let window = controller.window {
                selectedWindows.append(window)
            }
            restored += 1
        }
        for window in selectedWindows {
            window.tabGroup?.selectedWindow = window
        }
        reportSkippedSessionFiles(missing)
        return restored > 0
    }

    /// A saved frame, moved onto an attached screen when the screen it was
    /// recorded on has gone away.
    ///
    /// Restoring a session captured with an external display otherwise puts
    /// every window somewhere nobody can reach, and because Downright quits
    /// with its last window there is no obvious way back.  Returns nil for a
    /// frame that carries no usable size, so the window keeps its own.
    static func reachableFrame(_ frame: NSRect) -> NSRect? {
        guard frame.width >= 1, frame.height >= 1 else { return nil }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return frame }
        // The title bar is the handle: if that strip is on a screen, the window
        // can be moved, resized, and closed by hand.
        let titleBar = NSRect(x: frame.minX, y: frame.maxY - 24, width: frame.width, height: 24)
        if screens.contains(where: { $0.visibleFrame.intersects(titleBar) }) { return frame }

        let target = (NSScreen.main ?? screens[0]).visibleFrame
        let size = NSSize(
            width: min(frame.width, target.width),
            height: min(frame.height, target.height)
        )
        return NSRect(
            x: target.midX - size.width / 2,
            y: target.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    // MARK: - Menu actions

    @objc func openRecentDocument(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        open(URL(fileURLWithPath: path))
    }

    @objc func clearRecentDocuments(_ sender: Any?) {
        DocumentStateStore.shared.clearRecents()
        startWindow?.reloadRecents([])
    }

    /// Forgetting one file re-reads the list rather than removing a row in
    /// place: the store also drops entries whose file is gone, so the panel
    /// after the write is the only list that is actually true.
    private func removeRecentDocument(_ path: String) {
        DocumentStateStore.shared.removeRecent(path: path)
        startWindow?.reloadRecents(
            DocumentStateStore.shared.recents(limit: StartWindowController.recentDisplayLimit)
        )
    }

    @objc func selectLightTheme(_ sender: NSMenuItem) {
        selectTheme(sender, for: .light)
    }

    @objc func selectDarkTheme(_ sender: NSMenuItem) {
        selectTheme(sender, for: .dark)
    }

    private func selectTheme(_ sender: NSMenuItem, for slot: ThemePreferenceSlot) {
        guard let name = sender.representedObject as? String else { return }
        Preferences.shared.update { $0.selectTheme(named: name, for: slot) }
    }

    @objc func toggleFollowSystemAppearance(_ sender: Any?) {
        Preferences.shared.update {
            $0.setFollowsSystemAppearance(!$0.followsSystemAppearance, showingDark: Self.isShowingDarkTheme)
        }
    }

    @objc func importTheme(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = L10n.tr("Choose a VS Code or Shiki theme")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let theme = try ThemeStore.shared.importVSCodeTheme(at: url)
            Preferences.shared.update { values in
                switch theme.appearance {
                case .light:
                    values.selectTheme(named: theme.name, for: .light)
                case .dark:
                    values.selectTheme(named: theme.name, for: .dark)
                case .auto:
                    values.selectTheme(named: theme.name, for: .light)
                    values.selectTheme(named: theme.name, for: .dark)
                }
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = L10n.tr("Couldn't import that theme")
            alert.runModal()
        }
    }

    @objc func revealThemesFolder(_ sender: Any?) {
        AppPaths.ensure(AppPaths.themesDirectory)
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: AppPaths.themesDirectory.path)
    }

    @objc func openProjectPage(_ sender: Any?) {
        starPrompt.retire()
        guard let url = URL(string: "https://github.com/ezzy1630/Downright") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc func showPreferences(_ sender: Any?) {
        showPreferences(selecting: nil)
    }

    /// Opens Settings, optionally on a named pane.  "Keyboard Shortcuts…" has
    /// to land on Keys, not on whichever pane was open last.
    func showPreferences(selecting pane: SettingsPane?) {
        let controller = preferencesWindow as? PreferencesWindowController ?? PreferencesWindowController()
        preferencesWindow = controller
        if let pane { controller.select(pane) }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// The one place that decides which theme is current.  Reading it back from
    /// preferences on every change — rather than only while the theme pair
    /// follows the system — is what makes the Appearance popups take effect
    /// without a relaunch.
    private func applySelectedTheme() {
        let appearance = Preferences.shared.values.followsSystemAppearance
            ? Self.macOSAppearance
            : NSApp.effectiveAppearance
        ThemeStore.shared.select(named: Preferences.shared.themeName(for: appearance))
    }

    /// The actual macOS preference, independent of any appearance an existing
    /// app window inherited before Follow System was enabled.
    private static var macOSAppearance: NSAppearance {
        let dark = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
        return NSAppearance(named: dark ? .darkAqua : .aqua) ?? NSApp.effectiveAppearance
    }

    @objc private func systemAppearanceDidChange(_ notification: Notification) {
        guard Preferences.shared.values.followsSystemAppearance else { return }
        NSApp.appearance = nil
        applySelectedTheme()
    }

    @objc private func preferencesDidChange() {
        applySelectedTheme()
        let currentLanguage = Preferences.shared.values.language
        if currentLanguage != lastAppliedLanguage {
            lastAppliedLanguage = currentLanguage
            NSApp.mainMenu = MainMenu.build()
            if let existing = startWindow {
                let wasVisible = existing.window?.isVisible == true
                existing.close()
                startWindow = nil
                if wasVisible {
                    showStartWindow()
                }
            }
            if let existing = preferencesWindow as? PreferencesWindowController {
                let wasVisible = existing.window?.isVisible == true
                let frame = existing.window?.frame
                let pane = existing.selectedPane
                if !wasVisible {
                    existing.close()
                    preferencesWindow = nil
                } else {
                    // Defer past the popup action currently tracking on the window.
                    DispatchQueue.main.async { [weak self, weak existing] in
                        guard let self, let existing, self.preferencesWindow === existing else { return }
                        existing.close()
                        self.preferencesWindow = nil
                        let rebuilt = PreferencesWindowController()
                        self.preferencesWindow = rebuilt
                        if let pane { rebuilt.select(pane) }
                        if let frame { rebuilt.window?.setFrame(frame, display: false) }
                        rebuilt.showWindow(nil)
                        rebuilt.window?.makeKeyAndOrderFront(nil)
                    }
                }
            }
            if let existing = preferencesWindow as? PreferencesWindowController {
                let wasVisible = existing.window?.isVisible == true
                let frame = existing.window?.frame
                let pane = existing.selectedPane
                if !wasVisible {
                    existing.close()
                    preferencesWindow = nil
                } else {
                    // Defer past the popup action currently tracking on the window.
                    DispatchQueue.main.async { [weak self, weak existing] in
                        guard let self, let existing, self.preferencesWindow === existing else { return }
                        existing.close()
                        self.preferencesWindow = nil
                        let rebuilt = PreferencesWindowController()
                        self.preferencesWindow = rebuilt
                        if let pane { rebuilt.select(pane) }
                        if let frame { rebuilt.window?.setFrame(frame, display: false) }
                        rebuilt.showWindow(nil)
                        rebuilt.window?.makeKeyAndOrderFront(nil)
                    }
                }
            }
        } else if let menu = NSApp.mainMenu {
            MainMenu.refreshKeyEquivalents(in: menu)
        }
    }

    // MARK: - Command routing

    /// Commands with no document — everything else is handled by the window
    /// controller further down the responder chain.
    func handleApplicationCommand(_ command: Command) -> Bool {
        switch command {
        case .newDocument:
            if let window = activeDocumentWindow,
               let controller = window.windowController as? DocumentWindowController,
               controller.handleNewDocumentCommand() {
                return true
            }
            newDocument()
            return true
        case .open: showOpenPanel(); return true
        // No document to close, so ⌘W means the window in front — the start
        // window included, which otherwise ignored the key entirely.
        case .close: NSApp.keyWindow?.performClose(nil); return true
        case .preferences: showPreferences(selecting: nil); return true
        case .showKeybindings: showPreferences(selecting: .keys); return true
        case .reloadTheme: ThemeStore.shared.reloadUserThemes(); return true
        case .compareFiles: showComparePanel(); return true
        // The palette has no menu validation in front of it, so it honours the
        // same precondition the menu item does.
        case .checkForUpdates:
            guard UpdateCoordinator.shared.canCheckForUpdates else { return true }
            UpdateCoordinator.shared.checkForUpdates()
            return true
        case .whatsNew: showWhatsNew(since: nil); return true
        case .toggleLightDark:
            toggleLightDarkTheme()
            return true
        case .taskPanel:
            guard let window = activeDocumentWindow,
                  let controller = window.windowController as? DocumentWindowController
            else { return false }
            controller.toggleTaskPanel()
            return true
        case .goToLine:
            return false  // handled by the document window controller
        default: return false
        }
    }

    func newDocument() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = DocumentTypes.contentTypes
        panel.nameFieldStringValue = "Untitled.md"
        panel.message = L10n.tr("Create a Markdown document")
        panel.prompt = L10n.tr("Create")
        // Cancel leaves the start window key and unchanged — do not dismiss it.
        guard panel.runModal() == .OK, let url = panel.url else {
            startWindow?.window?.makeKeyAndOrderFront(nil)
            return
        }
        do {
            let name = url.deletingPathExtension().lastPathComponent
            try Data("# \(name)\n\n".utf8)
                .write(to: url, options: .atomic)
        } catch {
            presentWriteFailure(error, url: url)
            startWindow?.window?.makeKeyAndOrderFront(nil)
            return
        }
        open(url, mode: .live)
    }

    private func presentWriteFailure(_ error: Error, url: URL) {
        let alert = NSAlert()
        alert.messageText = L10n.tr("Couldn't create %@", url.lastPathComponent)
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.runModal()
    }

    /// Toggles between the currently selected light and dark themes without
    /// opening Settings.  When following system appearance, it picks the
    /// opposite half of the pair and stops following.
    private func toggleLightDarkTheme() {
        let showsDark = !Self.isShowingDarkTheme
        Preferences.shared.update { values in
            values.showTheme(dark: showsDark) { name in
                ThemeStore.shared.themes.first { $0.name == name }.map(Self.isDark)
            }
        }
        // applySelectedTheme picks up the change from the notification.
    }

    /// What the reader is looking at now, which a fixed theme can make
    /// different from what macOS is set to.
    static var isShowingDarkTheme: Bool { isDark(ThemeStore.shared.current) }

    private static func isDark(_ theme: Theme) -> Bool {
        switch theme.appearance {
        case .light: return false
        case .dark: return true
        case .auto: return NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        }
    }

    // MARK: - Dock menu

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu(title: "Downright")
        let recents = DocumentStateStore.shared.recents(limit: 8)
        if recents.isEmpty {
            let none = NSMenuItem(title: L10n.tr("No recent files"), action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        } else {
            for recent in recents.prefix(8) {
                let item = NSMenuItem(
                    title: recent.displayName,
                    action: #selector(openRecentDocument(_:)),
                    keyEquivalent: ""
                )
                item.representedObject = recent.path
                item.target = self
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())
        let newItem = NSMenuItem(
            title: L10n.tr("New Document"),
            action: #selector(performDownrightCommand(_:)),
            keyEquivalent: "n"
        )
        newItem.keyEquivalentModifierMask = .command
        newItem.target = self
        newItem.representedObject = Command.newDocument.rawValue
        menu.addItem(newItem)
        return menu
    }

    // MARK: - Warnings

    /// Something the user needs to know that must never stop them reading.
    private struct Warning {
        var title: String
        var message: String
    }

    private var pendingWarnings: [Warning] = []
    private var isPresentingWarning = false

    /// Queues a warning.  Sheets are window-modal, so they inform without
    /// blocking; a fault raised before any window exists waits for one rather
    /// than seizing the app during launch.
    private func warn(_ title: String, _ message: String) {
        pendingWarnings.append(Warning(title: title, message: message))
        flushWarnings()
    }

    private func flushWarnings() {
        guard !isPresentingWarning, !pendingWarnings.isEmpty else { return }
        guard let window = NSApp.keyWindow ?? NSApp.windows.first(where: \.isVisible) else { return }
        let warning = pendingWarnings.removeFirst()
        isPresentingWarning = true
        let alert = NSAlert()
        alert.messageText = warning.title
        alert.informativeText = warning.message
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n.tr("OK"))
        alert.beginSheetModal(for: window) { [weak self] _ in
            guard let self else { return }
            self.isPresentingWarning = false
            self.flushWarnings()
        }
    }

    private func reportSettingsWriteFailure(_ error: Error) {
        warn(
            L10n.tr("Downright can't save your settings"),
            L10n.tr("Your changes are in effect for now, but they won't survive a restart until Downright can write to its settings file. %@", error.localizedDescription)
        )
    }

    private func reportKeybindingsLoadFailure(_ error: Error) {
        warn(
            L10n.tr("Your keyboard shortcuts file couldn't be read"),
            L10n.tr("Downright is using its default shortcuts. Your file at %@ was left untouched so you can repair it; recording a shortcut in Settings replaces it. %@", AppPaths.keybindingsFile.path, error.localizedDescription)
        )
    }

    private func reportSettingsRecovery(backup: URL?) {
        let whereItWent = backup.map { L10n.tr("The old file is kept as %@.", $0.lastPathComponent) }
            ?? L10n.tr("The original file is still in Downright's Application Support folder. Changes made in this session won't be saved. Reopen Downright once the file is accessible.")
        warn(
            L10n.tr("Your settings file couldn't be read"),
            L10n.tr("Downright has started from its defaults. %@", whereItWent)
        )
    }

    private func reportUnavailableStorage(_ failures: [AppPaths.PreparationFailure]) {
        guard !failures.isEmpty else { return }
        let lost = failures.map { "• \($0.purpose.featureDescription)" }.joined(separator: "\n")
        warn(
            L10n.tr("Downright can't use its support folder"),
            L10n.tr("Until this is fixed, Downright can't save:\n\n%@\n\n%@", lost, failures[0].error.localizedDescription)
        )
    }

    private func reportSkippedSessionFiles(_ names: [String]) {
        guard !names.isEmpty else { return }
        let list = names.prefix(6).map { "• \($0)" }.joined(separator: "\n")
        let more = names.count > 6 ? L10n.tr("\n• and %lld more", names.count - 6) : ""
        warn(
            names.count == 1
                ? L10n.tr("One file from your last session is gone")
                : L10n.tr("Some files from your last session are gone"),
            L10n.tr("These weren't reopened because they're no longer where they were:\n\n%@%@", list, more)
        )
    }

    /// The two files a choice in Compare Files… stands for: the two chosen, or
    /// the one chosen beside the document that is open.
    static func comparisonPair(chosen: [URL], open: URL?) -> (left: URL, right: URL)? {
        switch chosen.count {
        case 2:
            return (chosen[0], chosen[1])
        case 1:
            guard let open, !FileIdentity.sameFile(open, chosen[0]) else { return nil }
            return (open, chosen[0])
        default:
            return nil
        }
    }

    private func showComparePanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = DocumentTypes.contentTypes
        let open = (activeDocumentWindow?.windowController as? DocumentWindowController)?.markdownDocument.url
        panel.message = open.map {
            L10n.tr("Choose two files to compare, or one to compare with “%@”", $0.lastPathComponent)
        } ?? L10n.tr("Choose two files to compare")
        panel.prompt = L10n.tr("Compare")
        guard panel.runModal() == .OK else { return }
        guard let pair = Self.comparisonPair(chosen: panel.urls, open: open) else {
            let alert = NSAlert()
            alert.messageText = L10n.tr("Choose two files to compare")
            alert.informativeText = L10n.tr("Hold ⌘ while clicking to choose the second file.")
            alert.addButton(withTitle: L10n.tr("OK"))
            alert.runModal()
            return
        }
        let controller = CompareWindowController(left: pair.left, right: pair.right)
        controller.showWindow(nil)
        comparisonWindows.append(controller)
        // A Compare window is a temporary surface; drop its controller the moment
        // the window closes so repeated comparisons do not accumulate objects
        // (and their notification observers) for the app's lifetime.
        //
        // Target/action rather than a block observer, because the block form
        // cannot express this.  The obvious spelling — capture a `var token` and
        // remove it from inside — silently does nothing: the observation block
        // is `@Sendable`, and a `@Sendable` closure captures a `var` **by
        // value**, so the token is captured while still `nil` and the later
        // assignment is invisible inside.  `removeObserver` was therefore never
        // reached and every comparison left a permanent registration behind —
        // the exact leak the block was written to prevent.  (The compiler says
        // so: "'token' mutated after capture by sendable closure".)
        //
        // The selector form needs no token: the notification carries the window,
        // which is the same value used to register, so the observation can
        // remove itself precisely.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(comparisonWindowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: controller.window
        )
    }

    /// `willClose` is posted on the main thread, so this lands on the actor the
    /// delegate is isolated to and may touch `comparisonWindows` directly —
    /// which the block form could not do either ("main actor-isolated property
    /// 'comparisonWindows' can not be mutated from a Sendable closure").
    @objc private func comparisonWindowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        NotificationCenter.default.removeObserver(
            self, name: NSWindow.willCloseNotification, object: window
        )
        comparisonWindows.removeAll { $0.window === window }
    }

    private var comparisonWindows: [CompareWindowController] = []
}

extension AppDelegate: CommandResponder {
    @objc func performDownrightCommand(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let command = MainMenu.command(for: item) else { return }
        guard !handleApplicationCommand(command) else { return }
        guard let window = activeDocumentWindow,
              let controller = window.windowController as? DocumentWindowController else { return }
        _ = controller.perform(command)
    }
}

extension AppDelegate: NSMenuItemValidation {
    /// The app delegate is the last responder to see a command item, so what
    /// it answers is the no-document state: Save and Print… must be disabled
    /// with only the start window up, not enabled and silently inert.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        MainMenu.validate(
            menuItem,
            in: .applicationOnly(canCheckForUpdates: UpdateCoordinator.shared.canCheckForUpdates)
        )
    }
}
