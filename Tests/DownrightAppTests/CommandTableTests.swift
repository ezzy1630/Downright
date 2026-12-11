import AppKit
import Foundation
import MarkdownCore
import Testing
@testable import DownrightApp

@Suite(.serialized)
@MainActor
struct CommandTableTests {

    private struct Placement {
        var command: Command
        var menuTitle: String
    }

    private func placements() -> [Placement] {
        // `MainMenu.build()` assigns NSApp.servicesMenu and friends.
        _ = NSApplication.shared
        var found: [Placement] = []
        func walk(_ menu: NSMenu, under title: String) {
            for item in menu.items {
                if let command = MainMenu.command(for: item) {
                    found.append(Placement(command: command, menuTitle: title))
                }
                if let submenu = item.submenu { walk(submenu, under: title) }
            }
        }
        for item in MainMenu.build().items {
            guard let submenu = item.submenu else { continue }
            walk(submenu, under: submenu.title)
        }
        return found
    }

    @Test func everyCommandAppearsInExactlyOneMenu() {
        let counts = placements().reduce(into: [Command: Int]()) { $0[$1.command, default: 0] += 1 }
        for command in Command.allCases {
            let count = counts[command] ?? 0
            if MainMenu.commandsHiddenFromMenuBar.contains(command) {
                #expect(count == 0, "\(command.rawValue) is on the hidden list but appears in a menu")
            } else {
                #expect(count == 1, "\(command.rawValue) appears in \(count) menus, expected 1")
            }
        }
    }

    @Test func everyCommandSitsInTheMenuItAdvertises() {
        for placement in placements() {
            #expect(
                placement.menuTitle == placement.command.menu.title,
                "\(placement.command.rawValue) says \(placement.command.menu.title), found under \(placement.menuTitle)"
            )
        }
    }

    @Test func applicationWindowAndHelpMenusComeFromTheTable() {
        let byMenu = Dictionary(grouping: placements(), by: \.menuTitle).mapValues { $0.map(\.command) }
        #expect(byMenu["Downright"]?.contains(.checkForUpdates) == true)
        #expect(byMenu["Downright"]?.contains(.preferences) == true)
        #expect(byMenu["Window"]?.contains(.splitView) == true)
        #expect(byMenu["Window"]?.contains(.pinWindow) == true)
        for command in Command.allCases where command.menu == .help {
            #expect(byMenu["Help"]?.contains(command) == true, "\(command.rawValue) is declared for Help")
        }
    }

    @Test func checkForUpdatesIsAnOrdinaryCommandItem() {
        _ = NSApplication.shared
        let appMenu = MainMenu.build().items.compactMap(\.submenu).first { $0.title == "Downright" }
        let item = appMenu?.items.first { $0.title == Command.checkForUpdates.title }
        #expect(item != nil)
        #expect(MainMenu.command(for: item ?? NSMenuItem()) == .checkForUpdates)
    }

    @Test func contentsOutlineKeepsOneCanonicalCommandAndPaletteNames() {
        #expect(Command.documentLens.title == "Contents / Outline")
        let model = CommandPaletteModel(commands: [.documentLens], bindings: { _ in [] })
        #expect(model.results.map(\.command) == [.documentLens])
        var outline = model
        outline.updateQuery("outline")
        #expect(outline.results.map(\.command) == [.documentLens])
        var contents = model
        contents.updateQuery("contents")
        #expect(contents.results.map(\.command) == [.documentLens])
    }

    @Test func standardMenuItemsExistWithTheirMacOSChords() {
        _ = NSApplication.shared
        var titles: [String: (String, NSEvent.ModifierFlags)] = [:]
        func walk(_ menu: NSMenu) {
            for item in menu.items {
                titles[item.title] = (item.keyEquivalent, item.keyEquivalentModifierMask)
                if let submenu = item.submenu { walk(submenu) }
            }
        }
        walk(MainMenu.build())

        #expect(titles["Paste and Match Style"]?.0 == "v")
        #expect(titles["Paste and Match Style"]?.1 == [.command, .shift])
        #expect(titles["Paste as Markdown"]?.0 == "")
        #expect(titles["Page Setup…"]?.0 == "p")
        #expect(titles["Page Setup…"]?.1 == [.command, .shift])
        #expect(titles["Enter Full Screen"]?.0 == "f")
        #expect(titles["Enter Full Screen"]?.1 == [.control, .command])
        for expected in [
            "Delete", "Find", "Spelling and Grammar", "Substitutions", "Transformations", "Speech",
            "Downright Help", "Markdown Reference", "Report an Issue", "Star Downright on GitHub",
            "Support Downright",
        ] {
            #expect(titles[expected] != nil, "the menu bar is missing \(expected)")
        }
    }

    @Test func supportMenuItemOpensGitHubSponsors() {
        _ = NSApplication.shared
        let helpMenu = MainMenu.build().items.compactMap(\.submenu).first { $0.title == "Help" }
        let item = helpMenu?.items.first { $0.title == "Support Downright" }
        #expect(item?.representedObject as? String == "https://github.com/sponsors/ezzy1630")
        #expect(item?.target === HelpLinkTarget.shared)
    }

    private static let everyModifierCombination: [NSEvent.ModifierFlags] = {
        let parts: [NSEvent.ModifierFlags] = [.command, .shift, .option, .control]
        return (0..<16).map { mask in
            parts.enumerated().reduce(into: NSEvent.ModifierFlags()) { flags, entry in
                if mask & (1 << entry.offset) != 0 { flags.insert(entry.element) }
            }
        }
    }()

    private static let everyKey = [
        "+", "-", "=", "left", "right", "up", "down", "space", "tab", "return",
        "backslash", "[", "]", ",", "0", "a",
    ]

    @Test func everyKeyAndModifierCombinationRoundTripsThroughJSON() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for key in Self.everyKey {
            for modifiers in Self.everyModifierCombination {
                let binding = KeyBinding(key, modifiers)
                let data = try encoder.encode(binding)
                let decoded = try decoder.decode(KeyBinding.self, from: data)
                #expect(decoded == binding, "\(binding.serialized) did not survive JSON")
                #expect(decoded.key == key)
            }
        }
    }

    @Test func legacyStringFormRoundTripsIncludingPlus() throws {
        for key in Self.everyKey {
            for modifiers in Self.everyModifierCombination {
                let binding = KeyBinding(key, modifiers)
                let parsed = try #require(
                    KeyBinding(parsing: binding.serialized), "failed to parse \(binding.serialized)"
                )
                #expect(parsed == binding)
            }
        }
        #expect(KeyBinding(parsing: "cmd++") == KeyBinding("+", .command))
        #expect(KeyBinding(parsing: "+") == KeyBinding("+"))
        #expect(KeyBinding(parsing: "shift+cmd++") == KeyBinding("+", [.command, .shift]))
    }

    @Test func legacyStringBindingsStillDecode() throws {
        let data = Data(#"{"overrides":{"save":["opt+cmd+s"]},"vimKeysEnabled":true}"#.utf8)
        guard case .loaded(let vim, let overrides) = KeybindingLoad.decode(data) else {
            Issue.record("a legacy string file must still load")
            return
        }
        #expect(vim)
        #expect(overrides[.save] == [KeyBinding("s", [.command, .option])])
    }

    @Test func aPlusOverrideSurvivesAWriteAndReadCycle() throws {
        let stored = KeybindingLoad.Stored(
            vimKeysEnabled: true,
            overrides: [
                Command.increaseTextSize.rawValue: [KeyBinding("+", [.command, .shift])],
                Command.save.rawValue: [KeyBinding("s", .command)],
            ]
        )
        let data = try JSONEncoder().encode(stored)
        guard case .loaded(let vim, let overrides) = KeybindingLoad.decode(data) else {
            Issue.record("a `+` binding must not make the file undecodable")
            return
        }
        #expect(vim)
        #expect(overrides[.increaseTextSize] == [KeyBinding("+", [.command, .shift])])
        #expect(overrides[.save] == [KeyBinding("s", .command)])
    }

    @Test func missingFileIsAbsentAndBadFileIsUnreadable() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CommandTableTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let missing = directory.appendingPathComponent("keybindings.json")
        guard case .absent = KeybindingLoad.read(contentsOf: missing) else {
            Issue.record("a missing file is the normal first run, not a failure")
            return
        }

        try Data("{ this is not json".utf8).write(to: missing)
        guard case .unreadable = KeybindingLoad.read(contentsOf: missing) else {
            Issue.record("a corrupt file must be reported, not silently replaced by defaults")
            return
        }

        try Data(#"{"overrides":{"save":[{"key":"s","modifiers":["hyper"]}]},"vimKeysEnabled":false}"#.utf8)
            .write(to: missing)
        guard case .unreadable = KeybindingLoad.read(contentsOf: missing) else {
            Issue.record("an unknown modifier must not decode")
            return
        }
    }

    @Test func menuValidationFollowsPreconditions() {
        let none = CommandContext.applicationOnly(canCheckForUpdates: false)
        #expect(Command.open.isEnabled(in: none))
        #expect(Command.preferences.isEnabled(in: none))
        #expect(!Command.save.isEnabled(in: none))
        #expect(!Command.printDocument.isEnabled(in: none))
        #expect(!Command.exportPDF.isEnabled(in: none))
        #expect(!Command.checkForUpdates.isEnabled(in: none))
        #expect(Command.checkForUpdates.isEnabled(in: .applicationOnly(canCheckForUpdates: true)))

        let unsaved = CommandContext(hasDocument: true)
        #expect(Command.save.isEnabled(in: unsaved))
        #expect(Command.printDocument.isEnabled(in: unsaved))
        #expect(!Command.revealInFinder.isEnabled(in: unsaved))
        #expect(!Command.versionTimeline.isEnabled(in: unsaved))
        #expect(!Command.exportSelectionAsImage.isEnabled(in: unsaved))

        let saved = CommandContext(hasDocument: true, documentHasFile: true, hasSelection: true)
        #expect(Command.revealInFinder.isEnabled(in: saved))
        #expect(Command.versionTimeline.isEnabled(in: saved))
        #expect(Command.exportSelectionAsImage.isEnabled(in: saved))
        #expect(Command.useSelectionForFind.isEnabled(in: saved))
    }

    @Test func validationOnlyClaimsItemsThatCarryACommand() {
        let plain = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        #expect(MainMenu.validate(plain, in: .applicationOnly(canCheckForUpdates: false)))
        #expect(!MainMenu.validate(MainMenu.commandItem(.save), in: .applicationOnly(canCheckForUpdates: false)))
    }

    @Test func defaultBindingsDoNotCollideWithinAScope() {
        let resolved = KeybindingDefaults.table
        for scope in CommandScope.allCases {
            var claimed: [KeyBinding: Command] = [:]
            for command in Command.allCases where command.scopes.contains(scope) {
                for binding in resolved[command] ?? [] {
                    if let owner = claimed[binding] {
                        Issue.record("\(binding.displayString) is claimed by \(owner.rawValue) and \(command.rawValue) in .\(scope.rawValue)")
                    }
                    claimed[binding] = command
                }
            }
        }
    }

    @Test func macOSConventionChordsAreLeftAlone() {
        let reserved: [(KeyBinding, String)] = [
            (KeyBinding("f", [.control, .command]), "Enter Full Screen"),
            (KeyBinding("p", [.command, .shift]), "Page Setup"),
            (KeyBinding("v", [.command, .shift]), "Paste and Match Style"),
            (KeyBinding("t", .command), "New Tab"),
            (KeyBinding("t", [.command, .shift]), "Reopen Closed Tab"),
            (KeyBinding("d", .command), "Duplicate"),
            (KeyBinding("up", .option), "moveParagraphBackward:"),
            (KeyBinding("down", .option), "moveParagraphForward:"),
        ]
        let all = KeybindingDefaults.table.flatMap { $0.value }
        for (binding, owner) in reserved {
            #expect(!all.contains(binding), "\(binding.displayString) belongs to \(owner)")
        }
        #expect(KeybindingDefaults.table[.resetTextSize] == [KeyBinding("0", .command)])
    }

    @Test func highFrequencyActionsHaveBindings() {
        for command in [
            Command.toggleTaskAtCaret, .indentList, .outdentList,
            .nextHeading, .previousHeading, .zoomLevel1, .zoomLevel5, .zoomIn, .zoomOut,
        ] {
            #expect(
                KeybindingDefaults.table[command]?.isEmpty == false,
                "\(command.rawValue) has no binding"
            )
        }
        for command in [Command.nextHeading, .previousHeading, .zoomLevel3] {
            #expect(command.scopes.contains(.live))
            let primary = KeybindingDefaults.table[command]?.first
            #expect(primary?.modifiers.contains(.command) == true)
        }
    }

    private func paletteModel(providers: [any QuickOpenProvider] = []) -> CommandPaletteModel {
        CommandPaletteModel(commands: Command.allCases, bindings: { _ in [] }, providers: providers)
    }

    @Test func quickResultsDoNotMatchTheRenderedSubtitle() {
        var model = paletteModel()
        model.updateQuery("doc")
        let commands = commands(in: model)
        #expect(commands.count < Command.allCases.count / 4)
        #expect(!commands.contains(.save))
        #expect(!commands.contains(.printDocument))
        #expect(commands.contains(.documentLens))
        #expect(commands.contains(.documentHealth))
    }

    @Test func quickResultsCarryTheirScoreAndStaySorted() {
        var model = paletteModel()
        model.updateQuery("timeline")
        let scores = model.quickResults.map(\.score)
        #expect(scores.first ?? 0 > 0)
        #expect(scores == scores.sorted(by: >))
        #expect(Set(commands(in: model)) == [.versionTimeline])
    }

    @Test func recencyBreaksTiesInTheListThatIsActuallyShown() {
        let entries = [
            CommandPaletteEntry(command: .documentLens, title: "Outline A", synonyms: [], binding: nil),
            CommandPaletteEntry(command: .taskPanel, title: "Outline B", synonyms: [], binding: nil),
        ]
        var model = CommandPaletteModel(entries: entries)
        model.updateQuery("outline")
        #expect(model.quickResults.map(\.score).allSatisfy { $0 == model.quickResults[0].score })
        #expect(commands(in: model).first == .documentLens)

        model.record(.taskPanel)
        #expect(commands(in: model).first == .taskPanel)
    }

    private func commands(in model: CommandPaletteModel) -> [Command] {
        model.quickResults.compactMap { result in
            guard case .command(let command) = result.action else { return nil }
            return command
        }
    }

    @Test func hashPrefixFiltersHeadings() {
        #expect(QuickOpenQuery("#intro").filter == .headings)
        #expect(QuickOpenQuery("#intro").terms == "intro")
        #expect(QuickOpenQuery("#task fix").filter == .tasks)
        #expect(QuickOpenQuery("#tasks").filter == .tasks)

        let document = MarkdownParser.parse("# Intro\n\n- [ ] ship it\n")
        let provider = CurrentDocumentQuickOpenProvider(document: document)
        let headings = provider.results(for: QuickOpenQuery("#intro"))
        #expect(headings.allSatisfy { $0.kind == .heading })
        #expect(headings.contains { $0.title == "Intro" })
    }

    @Test func providerResultsMatchSearchTextButNotSubtitle() {
        let url = URL(fileURLWithPath: "/tmp/notes/design.md")
        var model = paletteModel(providers: [RecentFilesQuickOpenProvider(files: [url])])
        model.updateQuery("file: notes")
        #expect(model.quickResults.contains { $0.action == .open(url) })
    }
}
