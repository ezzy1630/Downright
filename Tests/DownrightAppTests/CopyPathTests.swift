import AppKit
import MarkdownRender
import Testing
@testable import DownrightApp

@Suite(.serialized)
@MainActor
struct CopyPathTests {
    @Test
    func fileMenuAndPaletteOfferTheSameFileBackedCommand() throws {
        _ = NSApplication.shared
        let fileMenu = try #require(MainMenu.build().items.compactMap(\.submenu).first { $0.title == "File" })
        let item = try #require(fileMenu.items.first { $0.title == "Copy File Path" })
        let command = try #require(MainMenu.command(for: item))

        var palette = CommandPaletteModel(bindings: { _ in [] })
        palette.updateQuery("Copy File Path")
        #expect(palette.results.first?.command == command)
        #expect(command.isEnabled(in: CommandContext(hasDocument: true, documentHasFile: true)))
        #expect(!command.isEnabled(in: CommandContext(hasDocument: true)))
        #expect(!command.isEnabled(in: .applicationOnly(canCheckForUpdates: false)))
    }

    @Test
    func editorAndTitleMenusCopyTheCurrentFilesPathAndName() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("copy-path-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Plan #1 café.md")
        try "# Guide\n\nBody.\n".write(to: file, atomically: true, encoding: .utf8)

        let controller = DocumentWindowController()
        defer { controller.close() }
        let identity = try #require(controller.toolbarDocumentIdentityView)
        let target = ContextTarget(kind: .plain, sourceRange: NSRange(location: 0, length: 0))
        func editorMenu() -> NSMenu? {
            controller.markdownTextView(controller.primaryContainer.textView, wantsContextMenuFor: target)
        }
        #expect(editorMenu()?.items.contains { $0.title == "Copy File Path" } == false)
        #expect(identity.makePathMenu() == nil)

        let pasteboard = NSPasteboard.general
        let previousItems = (pasteboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        defer {
            pasteboard.clearContents()
            if !previousItems.isEmpty { pasteboard.writeObjects(previousItems) }
        }

        try controller.open(file, mode: .live)
        let context = try #require(editorMenu())
        let title = try #require(identity.makePathMenu())
        #expect(Array(title.items.prefix(2).map(\.title)) == ["Copy File Path", "Copy File Name"])
        #expect(!identity.mouseDownCanMoveWindow)
        for menu in [context, title] {
            let path = try #require(menu.items.first { $0.title == "Copy File Path" })
            #expect(MainMenu.command(for: path) == .copyPath)
            let copyPath = try #require(path.action)
            #expect(NSApp.sendAction(copyPath, to: path.target, from: path))
            #expect(pasteboard.string(forType: .string) == file.resolvingSymlinksInPath().path)

            let name = try #require(menu.items.first { $0.title == "Copy File Name" })
            let copyName = try #require(name.action)
            #expect(NSApp.sendAction(copyName, to: name.target, from: name))
            #expect(pasteboard.string(forType: .string) == file.lastPathComponent)
        }
    }
}
