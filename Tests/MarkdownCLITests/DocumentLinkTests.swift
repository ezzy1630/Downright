import Darwin
import Foundation
import Testing
@testable import drdownright

struct DocumentLinkTests {
    @Test(arguments: [
        "https://open?path=/tmp/file.md",
        "downright-cli://open?path=/tmp/file.md",
        "downright://save?path=/tmp/file.md",
        "downright://open/extra?path=/tmp/file.md",
        "downright://open/?path=/tmp/file.md",
        "downright://open:80?path=/tmp/file.md",
        "downright://open:?path=/tmp/file.md",
        "downright://user@open?path=/tmp/file.md",
        "downright://user:password@open?path=/tmp/file.md",
        "downright://@open?path=/tmp/file.md",
        "downright://open?path=/tmp/file.md#",
        "downright://open?path=/tmp/file.md#heading",
        "downright://open",
        "downright://open?line=1",
        "downright://open?path",
        "downright://open?path=",
        "downright://open?path=/tmp/file.md&",
        "downright://open?path=/tmp/file.md&save=1",
        "downright://open?path=/tmp/file.md&cmd=touch",
        "downright://open?path=/tmp/file.md;touch",
        "downright://open?path=/tmp/$(touch).md",
        "downright://open?path=/tmp/file.md&edit=1",
        "downright://open?path=/tmp/file.md&line=1&line=2",
        "downright://open?path=/tmp/file.md&p%61th=/tmp/other.md",
        "downright://open?path=/tmp/file.md&review=1&review=1",
        "downright://open?path=/tmp/file.md&review=0",
        "downright://open?path=/tmp/file.md&review=true",
        "downright://open?path=/tmp/file.md&line=",
        "downright://open?path=/tmp/file.md&line=0",
        "downright://open?path=/tmp/file.md&line=-1",
        "downright://open?path=/tmp/file.md&line=+1",
        "downright://open?path=/tmp/file.md&line=%201",
        "downright://open?path=/tmp/file.md&line=１",
        "downright://open?path=/tmp/file.md&line=1.2",
        "downright://open?path=/tmp/file.md&line=18446744073709551616",
        "downright://open?path=../file.md",
        "downright://open?path=~/file.md",
        "downright://open?path=file:///tmp/file.md",
        "downright://open?path=//server/share/file.md",
        "downright://open?path=%2F%2Fserver/share/file.md",
        "downright://open?path=%252Ftmp%252Ffile.md",
        "downright://open?path=/tmp/file.md/",
        "downright://open?path=/tmp/file.md%00.txt",
        "downright://open?path=/tmp/file%0A.md",
        "downright://open?path=/tmp/file%FF.md",
    ])
    func rejectsInvalidURLs(_ input: String) {
        #expect(URL(string: input).flatMap(DocumentLink.init(url:)) == nil)
    }

    @Test func rejectsExcessiveURLAndPathLengths() throws {
        let longQuery = try #require(URL(string: "downright://open?path=/tmp/file.md&line="
            + String(repeating: "0", count: 4096) + "1"))
        let longPath = "/tmp/" + String(repeating: "a", count: Int(PATH_MAX)) + ".md"
        let url = try #require(URL(string: "downright://open?path=" + longPath))
        #expect(DocumentLink(url: longQuery) == nil)
        #expect(DocumentLink(url: url) == nil)
        #expect(DocumentLink.url(path: longPath) == nil)
        #expect(DocumentLink.url(path: "/tmp/example.md", line: 0) == nil)
    }

    @Test func generatorRoundTripsReservedCharactersAndDecodesOnce() throws {
        let path = "/tmp/Plan #1 café + & = ( %2F.md"
        let url = try #require(DocumentLink.url(path: path, line: 42, review: true))
        let parsed = try #require(DocumentLink(url: url))
        #expect(parsed.path == path)
        #expect(parsed.line == 42)
        #expect(parsed.review)
        #expect(url.absoluteString.contains("%252F"))
        #expect(url.absoluteString.contains("%2B"))
        #expect(url.absoluteString.contains("%28"))

        let handWritten = try #require(URL(string: "downright://open?review=1&line=0042&path=%2Ftmp%2Ffile.md"))
        #expect(DocumentLink(url: handWritten)?.path == "/tmp/file.md")
        #expect(DocumentLink(url: handWritten)?.line == 42)
    }

    @Test func resolverCanonicalizesSymlinksAndDotComponentsAndKeepsLiteralPercent() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("document-link-\(UUID())", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let noteDir = root.appendingPathComponent("notes", isDirectory: true)
        try fm.createDirectory(at: noteDir, withIntermediateDirectories: true)
        let note = root.appendingPathComponent("Plan %2F & café.MDX")
        let data = Data("# Plan".utf8)
        try data.write(to: note)
        let alias = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(atPath: alias.path, withDestinationPath: "notes")
        let target = root.appendingPathComponent("symlink.md")
        try fm.createSymbolicLink(atPath: target.path, withDestinationPath: note.path)
        let expectedPath = try canonicalPath(note.path)

        for path in [note.path, target.path, alias.path + "/../" + note.lastPathComponent] {
            let url = try #require(DocumentLink.url(path: path))
            let link = try #require(DocumentLink(url: url))
            let file = try #require(link.openLocalFile())
            #expect(file.url.path == expectedPath)
            #expect(try file.readData() == data)
        }
    }

    @Test func resolverRejectsMissingNonMarkdownDirectoryFIFODeviceAndSymlinkLoop() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("document-link-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let directory = root.appendingPathComponent("directory.md", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let text = root.appendingPathComponent("plain.txt")
        try Data("not Markdown".utf8).write(to: text)
        let fifo = root.appendingPathComponent("pipe.md")
        try #require(mkfifo(fifo.path, 0o600) == 0)
        for (name, destination) in [
            ("wrong-extension.md", text.path), ("device.md", "/dev/null"),
            ("loop.md", "loop.md"), ("remote.md", "/net/unused/share/file.md"),
            ("missing-volume.md", "/Volumes/Downright-unmounted-\(UUID())/file.md"),
        ] {
            try fm.createSymbolicLink(atPath: root.appendingPathComponent(name).path, withDestinationPath: destination)
        }
        for path in [directory, text, fifo] + [
            "absent.md", "wrong-extension.md", "device.md", "loop.md", "remote.md", "missing-volume.md",
        ].map({ root.appendingPathComponent($0) }) {
            let url = try #require(DocumentLink.url(path: path.path))
            #expect(DocumentLink(url: url)?.openLocalFile() == nil, "\(path.path)")
        }
    }

    @Test func rejectsMountsAndAliasesBeforeLookup() {
        let volumes = LocalLinkVolumes(mounts: [
            "/": true, "/volumes/ssd": true, "/volumes/server": false, "/users/guest/remote": false,
        ])
        #expect(volumes.permits("/Volumes/SSD/Doc.md"))
        #expect(!volumes.permits("/Volumes/Server/Doc.md"))
        #expect(!volumes.permits("/Volumes/Stale/Doc.md"))
        #expect(!volumes.permits("/Users/Guest/REMOTE/Doc.md"))
        #expect(!volumes.permits("/System/Volumes/Data/Users/Guest/Remote/Doc.md"))
        #expect(!volumes.permits("/Network/Servers/Example/Doc.md"))
        #expect(!volumes.permits("/home/other/Doc.md"))
        #expect(!volumes.permits("/net/other/Doc.md"))
    }

    @Test func initialReadUsesTheVerifiedFileAfterThePathIsReplaced() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("document-link-file-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let note = root.appendingPathComponent("plan.md")
        let original = Data("# Plan".utf8)
        try original.write(to: note)
        let link = try #require(DocumentLink.url(path: note.path).flatMap(DocumentLink.init(url:)))
        let opened = try #require(link.openLocalFile())
        try fm.removeItem(at: note)
        try #require(mkfifo(note.path, 0o600) == 0)
        #expect(try opened.readData() == original)
        #expect(link.openLocalFile() == nil)
    }

    @Test func cliParsesALinkAndPrintsItWithoutAnApp() throws {
        #expect(try MarkdownCLI.parse(["link", "plan.md", "--line", "42"]) == .link(path: "plan.md", line: 42))
        #expect(try MarkdownCLI.parse(["link", "--", "-plan.md"]) == .link(path: "-plan.md", line: nil))
        for arguments in [
            [], ["plan.md", "other.md"], ["plan.md", "--line"], ["plan.md", "--line", "+1"],
            ["plan.md", "--line", "0"], ["plan.md", "--line", "1", "--line", "2"],
            ["plan.md", "--review"],
        ] {
            #expect(throws: MarkdownCLI.ParseError.self) { try MarkdownCLI.parse(["link"] + arguments) }
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("document-link-cli-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let note = root.appendingPathComponent("Plan #1 café.md")
        try Data("# Plan".utf8).write(to: note)
        let cli = try #require(ProcessInfo.processInfo.environment["DOWNRIGHT_TEST_CLI_EXECUTABLE"])
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli)
        process.currentDirectoryURL = root
        process.arguments = ["link", note.lastPathComponent, "--line", "42"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let printedURL = try #require(URL(string: printed.trimmingCharacters(in: .newlines)))
        let parsed = try #require(DocumentLink(url: printedURL))
        #expect(try parsed.path == canonicalPath(note.path))
        #expect(parsed.line == 42)
        #expect(!parsed.review)
    }

    private func canonicalPath(_ path: String) throws -> String {
        let resolved = try #require(realpath(path, nil))
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
