import AppKit

/// Every command in the app, in one declarative table (§7.2).
///
/// The menu bar, the keybinding editor, the command palette, and the context
/// menus are all *derived* from this table.  That is the point: a binding you
/// can see in the menu is by construction the binding the keyboard layer
/// dispatches, and adding a command in one place makes it remappable, listed,
/// and discoverable without touching four files.
enum Command: String, CaseIterable, Codable {
    // Modes and views
    case sourceMode, splitView, pinWindow, focusMode, typewriterScrolling
    case statusBar
    case taskPanel, versionTimeline, compareFiles
    case frontMatterEditor, tableEditor, assetDoctor
    case commandPalette, documentLens, readerProfiles, loadRemoteImages
    case documentHealth, renderTargets, reviewPanel, workspace, localAI

    // Navigation
    case nextHeading, previousHeading, nextChange, previousChange
    /// Clears every change mark and moves the review baseline forward (§8.1).
    /// The only other way to reach this was the Review / Keep mine / Take
    /// theirs bar, which is raised by a live external write and dismissed with
    /// it — so a reader who came back to a rewritten file later had no way at
    /// all to put the highlighting out.
    case markChangesReviewed
    case followLinkAtCaret, nextLink, previousLink
    case scrollDown, scrollUp, pageDown, pageUp, documentStart, documentEnd
    case goBack, goForward

    // Structural zoom (§5.2)
    case zoomLevel1, zoomLevel2, zoomLevel3, zoomLevel4, zoomLevel5, zoomIn, zoomOut

    // Find (§9.4)
    case find, findNext, findPrevious, findReplace, findInSiblings, useSelectionForFind

    // Restructuring (§9.2)
    case promoteHeading, demoteHeading
    case headingLevel1, headingLevel2, headingLevel3, headingLevel4, headingLevel5, headingLevel6
    case headingToBody, moveBlockUp, moveBlockDown
    case foldSection, unfoldSection, foldAll, unfoldAll
    case convertToParagraph, convertToBulletList, convertToNumberedList
    case convertToTaskList, convertToBlockquote
    case sortListAlphabetically, sortListByState, insertTableOfContents, tidyDocument

    // Editing (§6.4)
    case toggleBold, toggleItalic, insertLink, toggleStrikethrough, toggleInlineCode
    case indentList, outdentList, toggleTaskAtCaret

    // Files and export (§9.5)
    case newDocument, open, save, saveAs, revealInFinder, openInEditor, close
    /// Previews the file the caret is on — a path token, or a link to a local
    /// file — in the system Quick Look panel, the same affordance Space gives
    /// in Finder.  Embedded images take the app's own lightbox instead.
    case quickLook
    case copyAsMarkdown, copyAsRichText, copyAsPlainText, copySection, copySectionLink
    case printDocument, exportHTML, exportPDF, exportSelectionAsImage
    /// Hands the document to the system share sheet — Mail, Messages, AirDrop,
    /// Notes.  Two commands rather than one submenu because a share sheet is
    /// built around the items it was given: the reader chooses the
    /// representation first and the destination second, and there is no way to
    /// change the first once the sheet is up.
    case share, shareAsPDF
    case increaseTextSize, decreaseTextSize, resetTextSize
    case speakDocument, stopSpeaking

    // App
    case preferences, reloadTheme, showKeybindings, checkForUpdates
    /// Toggles between the light and dark theme without opening Settings.
    case toggleLightDark
    /// Jumps to a line number in the document.
    case goToLine

    var title: String {
        L10n.tr(englishTitle)
    }

    var englishTitle: String { Self.metadata[self]!.title }

    /// Where the command appears in the menu bar.
    ///
    /// `MainMenu` builds every menu from this, and the keybinding editor shows
    /// it in the "Menu" column, so a command placed here is a promise about
    /// where the user will find it.  `CommandTableTests` holds us to it.
    enum Menu: String, CaseIterable {
        case application, file, edit, format, view, navigate, document, window, help

        var title: String {
            // The app menu is named after the app, not after the enum case;
            // "Application" would be a lie in both the menu bar and Settings.
            switch self {
            case .application: return "Downright"
            case .file: return L10n.tr("File", context: "menu")
            case .edit: return L10n.tr("Edit", context: "menu")
            case .format: return L10n.tr("Format", context: "menu")
            case .view: return L10n.tr("View", context: "menu")
            case .navigate: return L10n.tr("Navigate", context: "menu")
            case .document: return L10n.tr("Document", context: "menu")
            case .window: return L10n.tr("Window", context: "menu")
            case .help: return L10n.tr("Help", context: "menu")
            }
        }
    }

    var menu: Menu { Self.metadata[self]!.menu }

    /// Modes in which the command is dispatchable.
    var scopes: Set<CommandScope> {
        Self.metadata[self]!.liveOnly ? [.live] : [.read, .live, .source]
    }

    /// What must hold before this command can do its job.  Menu validation is
    /// derived from this, so an item is never enabled in a state where running
    /// it would be a no-op.
    var requires: CommandPrecondition { Self.metadata[self]!.requires }

    /// One row of the command table: everything a new command needs beyond
    /// its name and its dispatch case.  Adding a command is one enum case,
    /// one row here, and one dispatch case — no parallel switches to edit.
    struct Info {
        var title: String
        var menu: Menu
        var requires: CommandPrecondition = .document
        var liveOnly = false
    }

    /// The whole registry, keyed by command.  `CommandTableTests` asserts
    /// this covers every case, so a missing row fails in tests, not at runtime.
    static let metadata: [Command: Info] = [
        .sourceMode: Info(title: "Source Focus", menu: .view),
        .splitView: Info(title: "Split View", menu: .window),
        .pinWindow: Info(title: "Pin Window", menu: .window),
        .focusMode: Info(title: "Focus Mode", menu: .view),
        .typewriterScrolling: Info(title: "Typewriter Scrolling", menu: .view),
        .statusBar: Info(title: "Status Bar", menu: .view),
        .taskPanel: Info(title: "Tasks", menu: .view),
        .versionTimeline: Info(title: "Version Timeline", menu: .file, requires: .documentWithFile),
        .compareFiles: Info(title: "Compare Files…", menu: .file, requires: .always),
        .frontMatterEditor: Info(title: "Front Matter", menu: .document),
        .tableEditor: Info(title: "Edit Table…", menu: .document, requires: .tableAtCaret),
        .assetDoctor: Info(title: "Asset Doctor", menu: .document),
        .commandPalette: Info(title: "Command Palette…", menu: .view),
        .documentLens: Info(title: "Contents / Outline", menu: .view),
        .readerProfiles: Info(title: "Reader Profiles", menu: .view),
        .loadRemoteImages: Info(title: "Load Remote Images", menu: .view),
        .documentHealth: Info(title: "Document Health", menu: .view),
        .renderTargets: Info(title: "Render Targets", menu: .view),
        .reviewPanel: Info(title: "Review", menu: .view),
        .workspace: Info(title: "Workspace", menu: .view),
        .localAI: Info(title: "On-Device AI", menu: .view),
        .nextHeading: Info(title: "Next Heading", menu: .navigate),
        .previousHeading: Info(title: "Previous Heading", menu: .navigate),
        .nextChange: Info(title: "Next Change", menu: .navigate, requires: .changeMarks),
        .previousChange: Info(title: "Previous Change", menu: .navigate, requires: .changeMarks),
        .markChangesReviewed: Info(title: "Mark Changes Reviewed", menu: .navigate, requires: .changeMarks),
        .followLinkAtCaret: Info(title: "Open Link at Caret", menu: .navigate),
        .nextLink: Info(title: "Next Link", menu: .navigate),
        .previousLink: Info(title: "Previous Link", menu: .navigate),
        .scrollDown: Info(title: "Scroll Down", menu: .navigate),
        .scrollUp: Info(title: "Scroll Up", menu: .navigate),
        .pageDown: Info(title: "Page Down", menu: .navigate),
        .pageUp: Info(title: "Page Up", menu: .navigate),
        .documentStart: Info(title: "Top of Document", menu: .navigate),
        .documentEnd: Info(title: "End of Document", menu: .navigate),
        .goBack: Info(title: "Back", menu: .navigate, requires: .backHistory),
        .goForward: Info(title: "Forward", menu: .navigate, requires: .forwardHistory),
        .zoomLevel1: Info(title: "Detail: Top-Level Headings", menu: .view),
        .zoomLevel2: Info(title: "Detail: Headings Through Level 2", menu: .view),
        .zoomLevel3: Info(title: "Detail: All Headings", menu: .view),
        .zoomLevel4: Info(title: "Detail: Outline and Summaries", menu: .view),
        .zoomLevel5: Info(title: "Detail: Full Document", menu: .view),
        .zoomIn: Info(title: "Show More Detail", menu: .view),
        .zoomOut: Info(title: "Show Less Detail", menu: .view),
        .find: Info(title: "Find…", menu: .edit),
        .findNext: Info(title: "Find Next", menu: .edit, requires: .findQuery),
        .findPrevious: Info(title: "Find Previous", menu: .edit, requires: .findQuery),
        .findReplace: Info(title: "Find and Replace…", menu: .edit),
        .findInSiblings: Info(title: "Find in Sibling Files…", menu: .edit, requires: .documentWithFile),
        .useSelectionForFind: Info(title: "Use Selection for Find", menu: .edit, requires: .selection),
        .promoteHeading: Info(title: "Promote Heading", menu: .format),
        .demoteHeading: Info(title: "Demote Heading", menu: .format),
        .headingLevel1: Info(title: "Heading 1", menu: .format),
        .headingLevel2: Info(title: "Heading 2", menu: .format),
        .headingLevel3: Info(title: "Heading 3", menu: .format),
        .headingLevel4: Info(title: "Heading 4", menu: .format),
        .headingLevel5: Info(title: "Heading 5", menu: .format),
        .headingLevel6: Info(title: "Heading 6", menu: .format),
        .headingToBody: Info(title: "Body Text", menu: .format),
        .moveBlockUp: Info(title: "Move Block Up", menu: .document),
        .moveBlockDown: Info(title: "Move Block Down", menu: .document),
        .foldSection: Info(title: "Fold Section", menu: .document),
        .unfoldSection: Info(title: "Unfold Section", menu: .document),
        .foldAll: Info(title: "Fold All", menu: .document),
        .unfoldAll: Info(title: "Unfold All", menu: .document),
        .convertToParagraph: Info(title: "Convert to Paragraph", menu: .format),
        .convertToBulletList: Info(title: "Convert to Bullet List", menu: .format),
        .convertToNumberedList: Info(title: "Convert to Numbered List", menu: .format),
        .convertToTaskList: Info(title: "Convert to Task List", menu: .format),
        .convertToBlockquote: Info(title: "Convert to Blockquote", menu: .format),
        .sortListAlphabetically: Info(title: "Sort List Alphabetically", menu: .document),
        .sortListByState: Info(title: "Sort List by Checkbox", menu: .document),
        .insertTableOfContents: Info(title: "Insert Table of Contents", menu: .document),
        .tidyDocument: Info(title: "Tidy Document…", menu: .document),
        .toggleBold: Info(title: "Bold", menu: .format, liveOnly: true),
        .toggleItalic: Info(title: "Italic", menu: .format, liveOnly: true),
        .insertLink: Info(title: "Link", menu: .format, liveOnly: true),
        .toggleStrikethrough: Info(title: "Strikethrough", menu: .format, liveOnly: true),
        .toggleInlineCode: Info(title: "Inline Code", menu: .format, liveOnly: true),
        .indentList: Info(title: "Indent", menu: .format, liveOnly: true),
        .outdentList: Info(title: "Outdent", menu: .format, liveOnly: true),
        .toggleTaskAtCaret: Info(title: "Toggle Task", menu: .format),
        .newDocument: Info(title: "New…", menu: .file, requires: .always),
        .open: Info(title: "Open…", menu: .file, requires: .always),
        .save: Info(title: "Save", menu: .file, requires: .unsavedChanges),
        .saveAs: Info(title: "Save As…", menu: .file),
        .revealInFinder: Info(title: "Reveal in Finder", menu: .file, requires: .documentWithFile),
        .openInEditor: Info(title: "Open in Editor", menu: .file, requires: .documentWithFile),
        .close: Info(title: "Close", menu: .file),
        // Not `.selection`: the caret sitting on a link is enough.
        .quickLook: Info(title: "Quick Look", menu: .file, requires: .quickLookTarget),
        .copyAsMarkdown: Info(title: "Copy as Markdown", menu: .edit),
        .copyAsRichText: Info(title: "Copy as Rich Text", menu: .edit),
        .copyAsPlainText: Info(title: "Copy as Plain Text", menu: .edit),
        .copySection: Info(title: "Copy Section", menu: .edit),
        .copySectionLink: Info(title: "Copy Link to Section", menu: .edit, requires: .documentWithFile),
        .printDocument: Info(title: "Print…", menu: .file),
        .exportHTML: Info(title: "Export HTML…", menu: .file),
        .exportPDF: Info(title: "Export PDF…", menu: .file),
        .exportSelectionAsImage: Info(title: "Export Selection as Image…", menu: .file, requires: .selection),
        .share: Info(title: "Share…", menu: .file),
        .shareAsPDF: Info(title: "Share as PDF…", menu: .file),
        .increaseTextSize: Info(title: "Bigger Text", menu: .view),
        .decreaseTextSize: Info(title: "Smaller Text", menu: .view),
        .resetTextSize: Info(title: "Actual Size", menu: .view),
        .speakDocument: Info(title: "Speak Selection or Document", menu: .edit),
        .stopSpeaking: Info(title: "Stop Speaking", menu: .edit, requires: .speaking),
        .preferences: Info(title: "Settings…", menu: .application, requires: .always),
        .reloadTheme: Info(title: "Reload Themes", menu: .view, requires: .always),
        .showKeybindings: Info(title: "Keyboard Shortcuts…", menu: .application, requires: .always),
        .checkForUpdates: Info(title: "Check for Updates…", menu: .application, requires: .updateCheck),
        .toggleLightDark: Info(title: "Toggle Light/Dark Theme", menu: .application, requires: .always),
        .goToLine: Info(title: "Go to Line…", menu: .navigate),
    ]

    func isEnabled(in context: CommandContext) -> Bool {
        requires.isSatisfied(in: context)
    }
}

enum CommandScope: String, Codable, CaseIterable {
    case read, live, source
}

// MARK: - Preconditions

/// The one condition a command needs before it can run.  A typed value rather
/// than a hand-written `validateMenuItem` switch, so the menu bar, the palette,
/// and any future toolbar all agree by construction.
enum CommandPrecondition: String, CaseIterable {
    /// Runs with no document open — the start-window state.
    case always
    /// Needs a document window.
    case document
    /// Needs a document that exists on disk (paths, siblings, history).
    case documentWithFile
    /// Needs a non-empty selection.
    case selection
    /// Needs a configured, idle updater.
    case updateCheck
    case unsavedChanges
    case findQuery
    case backHistory
    case forwardHistory
    case speaking
    case tableAtCaret
    /// Needs at least one live change mark to walk or to retire.
    case changeMarks
    /// Needs the caret to be on something with a file behind it.
    case quickLookTarget

    func isSatisfied(in context: CommandContext) -> Bool {
        switch self {
        case .always: return true
        case .document: return context.hasDocument
        case .changeMarks: return context.hasDocument && context.hasChangeMarks
        case .documentWithFile: return context.hasDocument && context.documentHasFile
        case .selection: return context.hasDocument && context.hasSelection
        case .updateCheck: return context.canCheckForUpdates
        case .unsavedChanges:
            return context.hasDocument && (context.hasUnsavedChanges || !context.documentHasFile)
        case .findQuery: return context.hasDocument && context.hasFindQuery
        case .backHistory: return context.hasDocument && context.canGoBack
        case .forwardHistory: return context.hasDocument && context.canGoForward
        case .speaking: return context.hasDocument && context.isSpeaking
        case .tableAtCaret: return context.hasDocument && context.caretIsInTable
        case .quickLookTarget: return context.hasDocument && context.hasQuickLookTarget
        }
    }
}

/// The facts a `CommandPrecondition` is evaluated against.  Callers assemble
/// one from whatever they own; the policy above stays pure and testable.
struct CommandContext: Equatable {
    var hasDocument: Bool
    var documentHasFile: Bool
    var hasSelection: Bool
    var canCheckForUpdates: Bool
    var hasUnsavedChanges: Bool
    var hasFindQuery: Bool
    var canGoBack: Bool
    var canGoForward: Bool
    var isSpeaking: Bool
    var caretIsInTable: Bool
    /// At least one unexpired change mark is on the page.
    var hasChangeMarks: Bool
    /// The caret or selection is on a link, path token, or image.
    var hasQuickLookTarget: Bool

    init(
        hasDocument: Bool = false,
        documentHasFile: Bool = false,
        hasSelection: Bool = false,
        canCheckForUpdates: Bool = false,
        hasUnsavedChanges: Bool = false,
        hasFindQuery: Bool = false,
        canGoBack: Bool = false,
        canGoForward: Bool = false,
        isSpeaking: Bool = false,
        caretIsInTable: Bool = false,
        hasChangeMarks: Bool = false,
        hasQuickLookTarget: Bool = false
    ) {
        self.hasDocument = hasDocument
        self.documentHasFile = documentHasFile
        self.hasSelection = hasSelection
        self.canCheckForUpdates = canCheckForUpdates
        self.hasUnsavedChanges = hasUnsavedChanges
        self.hasFindQuery = hasFindQuery
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.isSpeaking = isSpeaking
        self.caretIsInTable = caretIsInTable
        self.hasChangeMarks = hasChangeMarks
        self.hasQuickLookTarget = hasQuickLookTarget
    }

    /// No document anywhere — what the app menu sees while only the start
    /// window is up.
    static func applicationOnly(canCheckForUpdates: Bool) -> CommandContext {
        CommandContext(canCheckForUpdates: canCheckForUpdates)
    }
}

// MARK: - Key bindings

/// A single chord.
///
/// Serialised as `{"key": "+", "modifiers": ["command"]}`.  The old
/// `"cmd++"` string form is still *read* so existing files keep working, but
/// it is never written: it could not represent `+` without ambiguity, and a
/// binding it failed to parse took the whole keybindings file down with it.
struct KeyBinding: Codable, Hashable {
    var key: String                  // "e", "space", "left", "[", "+"
    var modifiers: NSEvent.ModifierFlags

    init(_ key: String, _ modifiers: NSEvent.ModifierFlags = []) {
        self.key = key
        self.modifiers = KeyBinding.normalized(modifiers)
    }

    /// Modifier bits that actually mean something to a shortcut.  Caps Lock and
    /// Fn are sticky state, not a chord, and an enabled Caps Lock must not make
    /// `⌘S` stop matching.  Applied on construction and on every equality/hash
    /// so a stored binding and an incoming event always agree.
    static func normalized(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        flags.intersection([.command, .shift, .option, .control, .numericPad])
    }

    /// The modifier names used on disk.  A typed value, so an unknown name is
    /// a decode error the user is told about rather than a silently dropped
    /// modifier that changes what their shortcut does.
    enum Modifier: String, Codable, CaseIterable {
        case control, option, shift, command, numericPad

        var flag: NSEvent.ModifierFlags {
            switch self {
            case .control: return .control
            case .option: return .option
            case .shift: return .shift
            case .command: return .command
            case .numericPad: return .numericPad
            }
        }

        /// Stable order, so the file does not churn between writes.
        static func names(in flags: NSEvent.ModifierFlags) -> [Modifier] {
            allCases.filter { flags.contains($0.flag) }
        }

        static func flags(_ names: [Modifier]) -> NSEvent.ModifierFlags {
            names.reduce(into: NSEvent.ModifierFlags()) { $0.insert($1.flag) }
        }
    }

    // MARK: Serialisation

    private enum CodingKeys: String, CodingKey { case key, modifiers }

    /// Legacy string form, kept for reading old files and for diagnostics.
    ///
    /// `"cmd++"` (⌘ plus the `+` key) is the case that used to be unreadable:
    /// splitting on `+` and dropping empty parts left no key at all.
    init?(parsing string: String) {
        var parts = string.lowercased()
            .split(separator: "+", omittingEmptySubsequences: false)
            .map(String.init)
        // "+" → ["", ""] and "cmd++" → ["cmd", "", ""]: two empty tails are the
        // literal `+` key, not two empty components.
        if parts.count >= 2, parts[parts.count - 1].isEmpty, parts[parts.count - 2].isEmpty {
            parts.removeLast(2)
            parts.append("+")
        }
        guard let key = parts.popLast(), !key.isEmpty else { return nil }
        var flags: NSEvent.ModifierFlags = []
        for part in parts {
            switch part {
            case "cmd", "command": flags.insert(.command)
            case "shift": flags.insert(.shift)
            case "opt", "option", "alt": flags.insert(.option)
            case "ctrl", "control": flags.insert(.control)
            default: return nil
            }
        }
        self.init(key, flags)
    }

    var serialized: String {
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("ctrl") }
        if modifiers.contains(.option) { parts.append("opt") }
        if modifiers.contains(.shift) { parts.append("shift") }
        if modifiers.contains(.command) { parts.append("cmd") }
        parts.append(key)
        return parts.joined(separator: "+")
    }

    init(from decoder: Decoder) throws {
        if let container = try? decoder.singleValueContainer(),
           let raw = try? container.decode(String.self) {
            guard let parsed = KeyBinding(parsing: raw) else {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: decoder.codingPath, debugDescription: "bad key binding \"\(raw)\"")
                )
            }
            self = parsed
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let key = try container.decode(String.self, forKey: .key)
        guard !key.isEmpty else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "key binding has an empty key")
            )
        }
        let modifiers = try container.decodeIfPresent([Modifier].self, forKey: .modifiers) ?? []
        self.init(key, Modifier.flags(modifiers))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(key, forKey: .key)
        try container.encode(Modifier.names(in: modifiers), forKey: .modifiers)
    }

    static func == (a: KeyBinding, b: KeyBinding) -> Bool {
        a.key == b.key && KeyBinding.normalized(a.modifiers) == KeyBinding.normalized(b.modifiers)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(key)
        hasher.combine(KeyBinding.normalized(modifiers).rawValue)
    }

    // MARK: Display

    /// `⌘⇧O`, `⌥↓`, `space`.
    var displayString: String {
        var out = ""
        if modifiers.contains(.control) { out += "⌃" }
        if modifiers.contains(.option) { out += "⌥" }
        if modifiers.contains(.shift) { out += "⇧" }
        if modifiers.contains(.command) { out += "⌘" }
        out += KeyBinding.displayKey(key)
        return out
    }

    static func displayKey(_ key: String) -> String {
        switch key {
        case "space": return "Space"
        case "left": return "←"
        case "right": return "→"
        case "up": return "↑"
        case "down": return "↓"
        case "return", "enter": return "↩"
        case "tab": return "⇥"
        case "escape", "esc": return "⎋"
        case "delete", "backspace": return "⌫"
        case "backslash": return "\\"
        default: return key.count == 1 ? key.uppercased() : key.capitalized
        }
    }

    /// The `keyEquivalent` string AppKit wants for a menu item.
    var menuKeyEquivalent: String {
        switch key {
        case "space": return " "
        case "left": return String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        case "right": return String(UnicodeScalar(NSRightArrowFunctionKey)!)
        case "up": return String(UnicodeScalar(NSUpArrowFunctionKey)!)
        case "down": return String(UnicodeScalar(NSDownArrowFunctionKey)!)
        case "return", "enter": return "\r"
        case "tab": return "\t"
        case "backslash": return "\\"
        default: return key
        }
    }

    /// Normalised key name for an incoming event, so lookup is a dictionary hit.
    static func key(for event: NSEvent) -> String? {
        switch Int(event.keyCode) {
        case 49: return "space"
        case 123: return "left"
        case 124: return "right"
        case 125: return "down"
        case 126: return "up"
        case 36, 76: return "return"
        case 48: return "tab"
        case 53: return "escape"
        case 51: return "delete"
        case 116: return "pageup"
        case 121: return "pagedown"
        default:
            guard let characters = event.charactersIgnoringModifiers, !characters.isEmpty else { return nil }
            return characters.lowercased()
        }
    }
}
