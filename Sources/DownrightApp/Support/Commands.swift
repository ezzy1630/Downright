import AppKit

enum Command: String, CaseIterable, Codable {
    case sourceMode, splitView, pinWindow, focusMode, typewriterScrolling
    case statusBar, verticalTabs, collapseVerticalTabs
    case taskPanel, versionTimeline, compareFiles
    case frontMatterEditor, tableEditor, assetDoctor
    case commandPalette, documentLens, readerProfiles, loadRemoteImages
    case documentHealth, renderTargets, visualDebugger, reviewPanel, workspace, localAI

    case nextHeading, previousHeading, nextChange, previousChange
    case reviewChanges, markChangesReviewed
    case followLinkAtCaret, nextLink, previousLink
    case scrollDown, scrollUp, pageDown, pageUp, documentStart, documentEnd
    case goBack, goForward

    case zoomLevel1, zoomLevel2, zoomLevel3, zoomLevel4, zoomLevel5, zoomIn, zoomOut

    case find, findNext, findPrevious, findReplace, findInSiblings, useSelectionForFind

    case promoteHeading, demoteHeading
    case headingLevel1, headingLevel2, headingLevel3, headingLevel4, headingLevel5, headingLevel6
    case headingToBody, moveBlockUp, moveBlockDown
    case foldSection, unfoldSection, foldAll, unfoldAll
    case convertToParagraph, convertToBulletList, convertToNumberedList
    case convertToTaskList, convertToBlockquote
    case sortListAlphabetically, sortListByState, insertTableOfContents, tidyDocument

    case toggleBold, toggleItalic, insertLink, toggleStrikethrough, toggleInlineCode
    case indentList, outdentList, toggleTaskAtCaret

    case newDocument, open, save, saveAs, revealInFinder, openInEditor, copyPath, copyDocumentLink, close
    case quickLook
    case copyAsMarkdown, copyAsRichText, copyAsPlainText, copySection, copySectionLink
    case copyComments
    case printDocument, exportHTML, exportPDF, exportSelectionAsImage
    case share, shareAsPDF
    case increaseTextSize, decreaseTextSize, resetTextSize
    case speakDocument, stopSpeaking

    case preferences, reloadTheme, showKeybindings, checkForUpdates, whatsNew
    case toggleLightDark
    case goToLine

    var title: String {
        L10n.tr(englishTitle)
    }

    var englishTitle: String {
        switch self {
        case .sourceMode: return "Source Focus"
        case .splitView: return "Split View"
        case .pinWindow: return "Pin Window"
        case .focusMode: return "Focus Mode"
        case .typewriterScrolling: return "Typewriter Scrolling"
        case .statusBar: return "Status Bar"
        case .verticalTabs: return "Vertical Tabs"
        case .collapseVerticalTabs: return "Collapse Vertical Tabs"
        case .taskPanel: return "Tasks"
        case .versionTimeline: return "Version Timeline"
        case .compareFiles: return "Compare Files…"
        case .frontMatterEditor: return "Front Matter"
        case .tableEditor: return "Edit Table…"
        case .assetDoctor: return "Check Images"
        case .commandPalette: return "Command Palette…"
        case .documentLens: return "Contents / Outline"
        case .readerProfiles: return "Reader Profiles"
        case .loadRemoteImages: return "Load Remote Images"
        case .documentHealth: return "Document Health"
        case .renderTargets: return "Compatibility"
        case .visualDebugger: return "Selection Details"
        case .reviewPanel: return "Review"
        case .workspace: return "Workspace"
        case .localAI: return "On-Device AI"
        case .nextHeading: return "Next Heading"
        case .previousHeading: return "Previous Heading"
        case .nextChange: return "Next Change"
        case .previousChange: return "Previous Change"
        case .reviewChanges: return "Review Changes"
        case .markChangesReviewed: return "Mark Changes Reviewed"
        case .followLinkAtCaret: return "Open Link at Caret"
        case .nextLink: return "Next Link"
        case .previousLink: return "Previous Link"
        case .scrollDown: return "Scroll Down"
        case .scrollUp: return "Scroll Up"
        case .pageDown: return "Page Down"
        case .pageUp: return "Page Up"
        case .documentStart: return "Top of Document"
        case .documentEnd: return "End of Document"
        case .goBack: return "Back"
        case .goForward: return "Forward"
        case .zoomLevel1: return "Detail: Top-Level Headings"
        case .zoomLevel2: return "Detail: Headings Through Level 2"
        case .zoomLevel3: return "Detail: All Headings"
        case .zoomLevel4: return "Detail: Outline and Summaries"
        case .zoomLevel5: return "Detail: Full Document"
        case .zoomIn: return "Show More Detail"
        case .zoomOut: return "Show Less Detail"
        case .find: return "Find…"
        case .findNext: return "Find Next"
        case .findPrevious: return "Find Previous"
        case .findReplace: return "Find and Replace…"
        case .findInSiblings: return "Find in Sibling Files…"
        case .useSelectionForFind: return "Use Selection for Find"
        case .promoteHeading: return "Promote Heading"
        case .demoteHeading: return "Demote Heading"
        case .headingLevel1: return "Heading 1"
        case .headingLevel2: return "Heading 2"
        case .headingLevel3: return "Heading 3"
        case .headingLevel4: return "Heading 4"
        case .headingLevel5: return "Heading 5"
        case .headingLevel6: return "Heading 6"
        case .headingToBody: return "Body Text"
        case .moveBlockUp: return "Move Block Up"
        case .moveBlockDown: return "Move Block Down"
        case .foldSection: return "Fold Section"
        case .unfoldSection: return "Unfold Section"
        case .foldAll: return "Fold All"
        case .unfoldAll: return "Unfold All"
        case .convertToParagraph: return "Convert to Paragraph"
        case .convertToBulletList: return "Convert to Bullet List"
        case .convertToNumberedList: return "Convert to Numbered List"
        case .convertToTaskList: return "Convert to Task List"
        case .convertToBlockquote: return "Convert to Blockquote"
        case .sortListAlphabetically: return "Sort List Alphabetically"
        case .sortListByState: return "Sort List by Checkbox"
        case .insertTableOfContents: return "Insert Table of Contents"
        case .tidyDocument: return "Tidy Document…"
        case .toggleBold: return "Bold"
        case .toggleItalic: return "Italic"
        case .insertLink: return "Link"
        case .toggleStrikethrough: return "Strikethrough"
        case .toggleInlineCode: return "Inline Code"
        case .indentList: return "Indent"
        case .outdentList: return "Outdent"
        case .toggleTaskAtCaret: return "Toggle Task"
        case .newDocument: return "New…"
        case .open: return "Open…"
        case .save: return "Save"
        case .saveAs: return "Save As…"
        case .quickLook: return "Quick Look"
        case .revealInFinder: return "Reveal in Finder"
        case .copyPath: return "Copy File Path"
        case .copyDocumentLink: return "Copy Link to Document"
        case .openInEditor: return "Open in Editor"
        case .close: return "Close"
        case .copyAsMarkdown: return "Copy as Markdown"
        case .copyAsRichText: return "Copy as Rich Text"
        case .copyAsPlainText: return "Copy as Plain Text"
        case .copySection: return "Copy Section"
        case .copySectionLink: return "Copy Link to Section"
        case .copyComments: return "Copy Comments"
        case .printDocument: return "Print…"
        case .exportHTML: return "Export HTML…"
        case .exportPDF: return "Export PDF…"
        case .exportSelectionAsImage: return "Export Selection as Image…"
        case .share: return "Share…"
        case .shareAsPDF: return "Share as PDF…"
        case .increaseTextSize: return "Bigger Text"
        case .decreaseTextSize: return "Smaller Text"
        case .resetTextSize: return "Actual Size"
        case .speakDocument: return "Speak Selection or Document"
        case .stopSpeaking: return "Stop Speaking"
        case .preferences: return "Settings…"
        case .reloadTheme: return "Reload Themes"
        case .showKeybindings: return "Keyboard Shortcuts…"
        case .checkForUpdates: return "Check for Updates…"
        case .whatsNew: return "What's New in Downright"
        case .toggleLightDark: return "Toggle Light/Dark Theme"
        case .goToLine: return "Go to Line…"
        }
    }

    enum Menu: String, CaseIterable {
        case application, file, edit, format, view, navigate, document, window, help

        var title: String {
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

    var menu: Menu {
        switch self {
        case .newDocument, .open, .save, .saveAs, .close, .revealInFinder, .openInEditor, .copyPath, .copyDocumentLink,
             .printDocument, .exportHTML, .exportPDF, .exportSelectionAsImage, .compareFiles,
             .versionTimeline, .share, .shareAsPDF, .quickLook:
            return .file
        case .copyAsMarkdown, .copyAsRichText, .copyAsPlainText, .copySection, .copySectionLink,
             .copyComments, .find, .findNext, .findPrevious, .findReplace, .findInSiblings, .useSelectionForFind,
             .speakDocument, .stopSpeaking:
            return .edit
        case .toggleBold, .toggleItalic, .insertLink, .toggleStrikethrough, .toggleInlineCode,
             .convertToParagraph, .convertToBulletList, .convertToNumberedList, .convertToTaskList,
             .convertToBlockquote, .indentList, .outdentList, .toggleTaskAtCaret,
             .promoteHeading, .demoteHeading, .headingLevel1, .headingLevel2, .headingLevel3,
             .headingLevel4, .headingLevel5, .headingLevel6, .headingToBody:
            return .format
        case .sourceMode, .zoomLevel1, .zoomLevel2, .zoomLevel3, .zoomLevel4,
             .zoomLevel5, .zoomIn, .zoomOut, .increaseTextSize, .decreaseTextSize, .resetTextSize,
             .focusMode, .typewriterScrolling, .statusBar, .verticalTabs, .collapseVerticalTabs, .taskPanel,
             .reloadTheme, .commandPalette, .documentLens,
             .readerProfiles, .loadRemoteImages, .documentHealth, .renderTargets, .visualDebugger,
             .reviewPanel, .workspace, .localAI:
            return .view
        case .nextHeading, .previousHeading, .nextChange, .previousChange,
             .reviewChanges, .markChangesReviewed,
             .followLinkAtCaret, .nextLink, .previousLink, .scrollDown, .scrollUp,
             .pageDown, .pageUp, .documentStart, .documentEnd, .goBack, .goForward:
            return .navigate
        case .moveBlockUp, .moveBlockDown, .foldSection,
             .unfoldSection, .foldAll, .unfoldAll, .sortListAlphabetically, .sortListByState,
             .insertTableOfContents, .tidyDocument, .frontMatterEditor, .tableEditor,
             .assetDoctor:
            return .document
        case .splitView, .pinWindow:
            return .window
        case .preferences, .showKeybindings, .checkForUpdates, .toggleLightDark:
            return .application
        case .goToLine:
            return .navigate
        case .whatsNew:
            return .help
        }
    }

    var scopes: Set<CommandScope> {
        switch self {
        case .toggleBold, .toggleItalic, .insertLink, .toggleStrikethrough, .toggleInlineCode,
             .indentList, .outdentList:
            return [.live]
        default:
            return [.read, .live, .source]
        }
    }

    var requires: CommandPrecondition {
        switch self {
        case .newDocument, .open, .preferences, .showKeybindings,
             .reloadTheme, .compareFiles, .toggleLightDark, .whatsNew:
            return .always
        case .checkForUpdates:
            return .updateCheck
        case .save:
            return .unsavedChanges
        case .findNext, .findPrevious:
            return .findQuery
        case .goBack:
            return .backHistory
        case .goForward:
            return .forwardHistory
        case .stopSpeaking:
            return .speaking
        case .collapseVerticalTabs:
            return .collapsibleTabs
        case .copyComments:
            return .openComments
        case .tableEditor:
            return .tableAtCaret
        case .revealInFinder, .openInEditor, .copyPath, .copyDocumentLink, .versionTimeline, .copySectionLink, .findInSiblings:
            return .documentWithFile
        case .useSelectionForFind, .exportSelectionAsImage:
            return .selection
        case .quickLook:
            return .quickLookTarget
        case .share, .shareAsPDF:
            return .document
        case .nextChange, .previousChange, .markChangesReviewed:
            return .changeMarks
        default:
            return .document
        }
    }

    func isEnabled(in context: CommandContext) -> Bool {
        requires.isSatisfied(in: context)
    }
}

enum CommandScope: String, Codable, CaseIterable {
    case read, live, source
}

enum CommandPrecondition: String, CaseIterable {
    case always
    case document
    case documentWithFile
    case selection
    case updateCheck
    case unsavedChanges
    case findQuery
    case backHistory
    case forwardHistory
    case speaking
    case tableAtCaret
    case changeMarks
    case quickLookTarget
    case collapsibleTabs
    case openComments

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
        case .collapsibleTabs: return context.hasDocument && context.canCollapseTabs
        case .openComments: return context.hasDocument && context.hasOpenComments
        }
    }
}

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
    var hasChangeMarks: Bool
    var hasQuickLookTarget: Bool
    var canCollapseTabs: Bool
    var hasOpenComments: Bool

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
        hasQuickLookTarget: Bool = false,
        canCollapseTabs: Bool = false,
        hasOpenComments: Bool = false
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
        self.canCollapseTabs = canCollapseTabs
        self.hasOpenComments = hasOpenComments
    }

    static func applicationOnly(canCheckForUpdates: Bool) -> CommandContext {
        CommandContext(canCheckForUpdates: canCheckForUpdates)
    }
}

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

        static func names(in flags: NSEvent.ModifierFlags) -> [Modifier] {
            allCases.filter { flags.contains($0.flag) }
        }

        static func flags(_ names: [Modifier]) -> NSEvent.ModifierFlags {
            names.reduce(into: NSEvent.ModifierFlags()) { $0.insert($1.flag) }
        }
    }

    private enum CodingKeys: String, CodingKey { case key, modifiers }

    init?(parsing string: String) {
        var parts = string.lowercased()
            .split(separator: "+", omittingEmptySubsequences: false)
            .map(String.init)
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
