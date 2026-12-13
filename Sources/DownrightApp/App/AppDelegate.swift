import AppKit
import drdownright
import MarkdownCore
import MarkdownRender

enum DocumentOpenDisposition {
    case tab
    case window
}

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

    private static func identifier(of url: URL) -> (any NSObjectProtocol)? {
        try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
    }
}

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
    private var launchMode: RenderMode?
    private var launchLine: Int?
    private var launchReview = false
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

    func applicationWillFinishLaunching(_ notification: Notification) {
        hasFinishedLaunching = false
        reportUnavailableStorage(AppPaths.prepareAll())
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
        UpdateCoordinator.shared.start()
#if DEBUG
        if launchDemoUpdate {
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
        warningWindowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.flushWarnings() }
        }
        KeybindingStore.shared.onLoadFailure = { [weak self] error in
            self?.reportKeybindingsLoadFailure(error)
        }
        SnapshotStore.shared.schedulePrune()

        hasFinishedLaunching = true
        starPrompt.start()
        whatsNew.start()

        let launchedForDocumentLink = !pendingOpenURLs.isEmpty
            && pendingOpenURLs.allSatisfy { $0.scheme?.lowercased() == DocumentLink.scheme }
        let showingSetup = !launchedForDocumentLink && presentSetupIfNeeded()

        defer {
            terminationSignal = TerminationSignal { [weak self] in
                guard let self, !self.isConfirmingTermination else { return }
                NSApp.terminate(nil)
            }
            flushWarnings()
            if showingSetup { setupWindow?.window?.makeKeyAndOrderFront(nil) }
        }
        if drainPendingOpenURLs() { return }
        guard windowControllers.isEmpty else { return }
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
        for controller in windowControllers where controller.markdownDocument.isDirty {
            controller.window?.makeKeyAndOrderFront(nil)
            guard controller.confirmPendingChangesBeforeClose(
                markDiscardForWindowClose: true,
                presentPrompt: { alert in
                    watchdog?.withQuitPrompt { alert.runModal() } ?? alert.runModal()
                }
            ) else {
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
        let load = linkFile == nil ? DocumentLoad(url) : nil
        let controller = DocumentWindowController()
        do {
            try controller.open(
                url, mode: mode ?? launchMode ?? Preferences.shared.values.defaultMode,
                linkData: linkFile?.readData(), load: load
            )
        } catch {
            if linkFile != nil {
                reportDocumentLinkFailure()
                return nil
            }
            presentOpenFailure(error, url: url)
            if windowControllers.isEmpty { showStartWindow() }
            return nil
        }
        adopt(controller)
        let openedURL = controller.markdownDocument.url ?? url
        indexOpenedDocument(controller, at: url)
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

    private func indexOpenedDocument(_ controller: DocumentWindowController, at url: URL) {
        let parsed = controller.markdownDocument.currentParse()
        let openedURL = controller.markdownDocument.url ?? url
        let byteCount = try? openedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
        let canReuse = SpotlightMetadataImporter.accepts(url)
            && byteCount.map { $0 <= 2 * 1024 * 1024 } == true
        SpotlightIndexer.indexOpenedDocument(at: url, document: canReuse ? parsed : nil)
    }

    private func focusOpenDocument(at url: URL) -> DocumentWindowController? {
        guard let existing = windowControllers.first(where: {
            guard let open = $0.documentURL else { return false }
            return FileIdentity.sameFile(open, url)
        }) else { return nil }
        // An unreadable file closes its tab and is reported once; the caller
        // gets the closed controller rather than opening the file again.
        guard existing.buildRestoredDocumentIfNeeded() else { return existing }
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

    static let tourRetirementLaunch = 3

    static func shouldOfferTour(hasTakenTour: Bool, launchCount: Int) -> Bool {
        !hasTakenTour && launchCount <= tourRetirementLaunch
    }

    private func guideOffer(recents: [RecentDocument]) -> StartGuideOffer {
        guard WelcomeDocument.isAvailable else { return .unavailable }
        let values = Preferences.shared.values
        guard Self.shouldOfferTour(
            hasTakenTour: values.hasTakenTour, launchCount: values.launchCount
        ) else { return .unavailable }
        return Preferences.shared.isFirstRun && recents.isEmpty ? .primary : .secondary
    }

    @objc func takeTour(_ sender: Any?) {
        openWelcomeDocument()
    }

    func openWelcomeDocument() {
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

    private var windowForWhatsNewNotice: NSWindow? {
        if let window = startWindow?.window, window.isKeyWindow { return window }
        guard let controller = windowControllers.first(where: { $0.window?.isKeyWindow == true }),
              !controller.isFocusModeEnabled, controller.findBar == nil, controller.conflictBar == nil,
              controller.changeSummaryBar == nil, controller.inspectorHost?.selectedSection == nil,
              controller.documentPanes.allSatisfy({ !$0.textView.hasMarkedText() })
        else { return nil }
        return controller.window
    }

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

    private func dismissStartWindow() {
        guard let controller = startWindow else { return }
        startWindow = nil
        let animated = !StyleSheet.current.reduceMotion
        controller.dismiss(animated: animated)
    }

    private struct SessionWindow: Codable {
        var path: String
        var frame: String
        var mode: String
        var tabGroup: Int?
        var tabOrder: Int?
        var selectedTab: Bool?
        var fullScreen: Bool?
    }

    func saveSession() {
        var groupIDs: [ObjectIdentifier: Int] = [:]
        var nextGroupID = 0
        let windows = windowControllers.compactMap { controller -> SessionWindow? in
            guard let url = controller.documentURL, let frame = controller.window?.frame else { return nil }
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
    func restoreSession() -> Bool {
        guard let windows = SavedFile.readOrMoveAside(AppPaths.sessionFile, decode: {
            try JSONDecoder().decode([SessionWindow].self, from: $0)
        }), !windows.isEmpty else { return false }

        var restored: [DocumentWindowController] = []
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
            guard !windowControllers.contains(where: {
                $0.documentURL.map { FileIdentity.sameFile($0, url) } == true
            }) else { continue }
            // Restored documents are named, not built: only a tab that is on
            // screen, or becomes key, costs a TextKit surface and its chrome.
            let controller = DocumentWindowController(
                restoring: url,
                mode: RenderMode(rawValue: entry.mode) ?? launchMode ?? Preferences.shared.values.defaultMode
            )
            guard let window = controller.window else { continue }
            adopt(controller)
            controller.onRestoreFailure = { [weak self, weak controller] error, url in
                guard let self else { return }
                // The window closes next; an unreadable file must not end the
                // app through the last-document behaviour.
                controller?.onClose = { [weak self, weak controller] in
                    guard let self else { return }
                    self.windowControllers.removeAll { $0 === controller }
                    self.scheduleSessionSave()
                    if self.windowControllers.isEmpty { self.showStartWindow() }
                }
                // Report after the tab has closed, so the alert never sits
                // over an empty document.
                DispatchQueue.main.async { [weak self] in self?.presentOpenFailure(error, url: url) }
            }
            controller.onRestoreBuilt = { [weak self, weak controller] url in
                guard let self, let controller else { return }
                self.indexOpenedDocument(controller, at: url)
            }
            if let frame = AppDelegate.reachableFrame(NSRectFromString(entry.frame)) {
                window.setFrame(frame, display: false)
            }
            let host = entry.tabGroup.flatMap { groupHosts[$0] }
            if let host {
                host.addTabbedWindow(window, ordered: .above)
            } else {
                window.orderFront(nil)
            }
            if entry.fullScreen == true {
                DispatchQueue.main.async { window.toggleFullScreen(nil) }
            }
            if let group = entry.tabGroup {
                groupHosts[group] = window
            }
            if entry.selectedTab == true {
                selectedWindows.append(window)
            }
            restored.append(controller)
        }
        for window in selectedWindows {
            window.tabGroup?.selectedWindow = window
        }
        let shown = restored.filter { controller in
            guard let window = controller.window else { return false }
            return (window.tabGroup?.selectedWindow ?? window) === window
        }
        for controller in shown { controller.buildRestoredDocumentIfNeeded() }
        reportSkippedSessionFiles(missing)
        guard let front = shown.last(where: { $0.window?.isVisible == true })?.window else {
            return windowControllers.contains { $0.window?.isVisible == true }
        }
        front.makeKeyAndOrderFront(nil)
        return true
    }

    static func reachableFrame(_ frame: NSRect) -> NSRect? {
        guard frame.width >= 1, frame.height >= 1 else { return nil }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return frame }
        let titleBar = NSRect(x: frame.minX, y: frame.maxY - 24, width: frame.width, height: 24)
        if let home = screens.first(where: { $0.visibleFrame.intersects(titleBar) })?.visibleFrame {
            // A window wider or taller than its screen cannot be dragged back
            // into shape once its edges are off every display, so it comes back
            // within the screen its title bar is on. A window that fits keeps
            // the place it was given, even partly off-screen.
            guard frame.width > home.width || frame.height > home.height else { return frame }
            let size = NSSize(width: min(frame.width, home.width), height: min(frame.height, home.height))
            let top = min(max(frame.maxY, home.minY + size.height), home.maxY)
            return NSRect(
                x: min(max(frame.minX, home.minX), home.maxX - size.width),
                y: top - size.height,
                width: size.width,
                height: size.height
            )
        }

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

    @objc func openRecentDocument(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        open(URL(fileURLWithPath: path))
    }

    @objc func clearRecentDocuments(_ sender: Any?) {
        DocumentStateStore.shared.clearRecents()
        startWindow?.reloadRecents([])
    }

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

    func showPreferences(selecting pane: SettingsPane?) {
        let controller = preferencesWindow as? PreferencesWindowController ?? PreferencesWindowController()
        preferencesWindow = controller
        if let pane { controller.select(pane) }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private func applySelectedTheme() {
        let appearance = Preferences.shared.values.followsSystemAppearance
            ? Self.macOSAppearance
            : NSApp.effectiveAppearance
        ThemeStore.shared.select(named: Preferences.shared.themeName(for: appearance))
    }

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
        case .close: NSApp.keyWindow?.performClose(nil); return true
        case .preferences: showPreferences(selecting: nil); return true
        case .showKeybindings: showPreferences(selecting: .keys); return true
        case .reloadTheme: ThemeStore.shared.reloadUserThemes(); return true
        case .compareFiles: showComparePanel(); return true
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

    private func toggleLightDarkTheme() {
        let showsDark = !Self.isShowingDarkTheme
        Preferences.shared.update { values in
            values.showTheme(dark: showsDark) { name in
                ThemeStore.shared.themes.first { $0.name == name }.map(Self.isDark)
            }
        }
    }

    static var isShowingDarkTheme: Bool { isDark(ThemeStore.shared.current) }

    private static func isDark(_ theme: Theme) -> Bool {
        switch theme.appearance {
        case .light: return false
        case .dark: return true
        case .auto: return NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        }
    }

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

    private struct Warning {
        var title: String
        var message: String
    }

    private var pendingWarnings: [Warning] = []
    private var isPresentingWarning = false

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
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(comparisonWindowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: controller.window
        )
    }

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
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        MainMenu.validate(
            menuItem,
            in: .applicationOnly(canCheckForUpdates: UpdateCoordinator.shared.canCheckForUpdates)
        )
    }
}
