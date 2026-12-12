import AppKit
import XCTest
import ImageIO
import MarkdownCore
import UniformTypeIdentifiers
import Vision

/// Acceptance coverage for the surface that SwiftPM's AppKit test runner
/// cannot provide: an actual Downright.app with a running display cycle.
final class DownrightActivatedAppTests: XCTestCase {
    private var app: XCUIApplication!
    private var root: URL!
    private var fixture: URL!
    private var host: URL!
    private var isProductionUpdaterSmoke = false

    override func setUpWithError() throws {
        continueAfterFailure = false

        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("downright-activated-app-\(UUID().uuidString)", isDirectory: true)
        let support = root.appendingPathComponent("support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        // Keep first-run registration UI out of this acceptance case. The app
        // still launches normally; only its state is isolated to this fixture.
        let preferences = #"{"hasAnsweredSetup":true,"lastSeenVersion":"999.0.0","restoreSession":false,"defaultMode":"live"}"#
        try Data(preferences.utf8).write(
            to: support.appendingPathComponent("preferences.json"),
            options: .atomic
        )

        fixture = root.appendingPathComponent("activated-fixture.md")
        let body = (1...80).map { "Paragraph \($0) keeps the live viewport exercised." }.joined(separator: "\n\n")
        try Data(("# Activated app fixture\n\n## First section\n\n" + body + "\n\n## Later section\n\nThe end.\n").utf8)
            .write(to: fixture, options: .atomic)

        // Resolve the host from the test bundle instead of Launch Services. A
        // developer may have another Downright.app open; URL-based UI testing
        // must still exercise this exact build product.
        let testBundle = Bundle(for: DownrightActivatedAppTests.self).bundleURL
        let runner = testBundle
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let productDirectory = runner.deletingLastPathComponent()
        let siblingHost = productDirectory.appendingPathComponent("Downright.app", isDirectory: true)
        host = FileManager.default.fileExists(atPath: siblingHost.path)
            ? siblingHost
            : runner
        XCTAssertTrue(FileManager.default.fileExists(atPath: host.path), "test host is missing: \(host.path)")
        let hostInfo = Bundle(url: host)?.infoDictionary ?? [:]
        isProductionUpdaterSmoke = hostInfo["CFBundleIdentifier"] as? String == "com.ezzy.downright"
            && hostInfo["SUFeedURL"] as? String != nil
        app = XCUIApplication(url: host)
        // A prior menu-bar session can leave AppKit with no restorable window.
        // Ignore that user-state input so this test always exercises the exact
        // fixture launch and does not depend on whichever Downright ran before it.
        app.launchArguments = [fixture.path, "-ApplePersistenceIgnoreState", "YES"]
        if isProductionUpdaterSmoke {
            // The release smoke intentionally drives the manual menu check;
            // automatic checks must not race that interaction on a fresh CI
            // machine and make the result nondeterministic.
            app.launchArguments += [
                "-SUEnableAutomaticChecks", "NO",
                "-SUAutomaticallyUpdate", "NO",
            ]
        }
        app.launchEnvironment["DOWNRIGHT_SUPPORT_DIRECTORY"] = support.path
        app.launchEnvironment["DOWNRIGHT_SHOW_ON_SCREEN"] = "1"
        app.launchEnvironment["DOWNRIGHT_DEBUG_LAYOUT"] = "1"
    }

    override func tearDown() {
        app?.terminate()
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    func testInlineImagesAndAnimationControlsKeepSourceExact() throws {
        let badge = NSImage(size: NSSize(width: 120, height: 24), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        let bitmap = try XCTUnwrap(badge.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: bitmap).representation(using: .png, properties: [:]))
        try png.write(to: root.appendingPathComponent("badge.png"))
        let gif = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(gif, UTType.gif.identifier as CFString, 2, nil))
        // Pause must remain observable while XCTest snapshots the control;
        // ImageIO otherwise writes this short fixture as a one-shot animation.
        CGImageDestinationSetProperties(destination, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
        ] as CFDictionary)
        for _ in 0..<2 {
            CGImageDestinationAddImage(destination, bitmap, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        try (gif as Data).write(to: root.appendingPathComponent("demo.gif"))
        let source = """
        # Image reading

        Before ![Inline badge](badge.png) after.

        <p>
        <img src="badge.png" width="90" height="18" alt="First badge">
        <img src="badge.png" width="90" height="18" alt="Second badge">
        </p>

        ![Animated demo](demo.gif)
        """
        let original = Data(source.utf8)
        try original.write(to: fixture)
        app.launch()
        app.activate()
        let play = app.buttons["Play image"].firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 20))
        play.click()
        let pause = app.buttons["Pause image"].firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        pause.click()
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        XCTAssertEqual(try Data(contentsOf: fixture), original)
        app.terminate()
        app.launch()
        app.activate()
        XCTAssertTrue(play.waitForExistence(timeout: 15))
        XCTAssertEqual(try Data(contentsOf: fixture), original)
        let capture = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        capture.name = "Inline images and paused animation"
        capture.lifetime = .keepAlways
        add(capture)
    }

    func testManyLocalImagesRemainVisibleAfterHover() throws {
        try assertManyLocalImagesRemainVisibleAfterHover(separator: "\n\n")
    }

    func testAdjacentLocalImageLinesRemainVisibleAfterHover() throws {
        try assertManyLocalImagesRemainVisibleAfterHover(separator: "\n")
    }

    private func assertManyLocalImagesRemainVisibleAfterHover(separator: String) throws {
        let image = NSImage(size: NSSize(width: 2048, height: 2048), flipped: false) { rect in
            NSColor(srgbRed: 1, green: 0.05, blue: 0.1, alpha: 1).setFill()
            rect.fill()
            return true
        }
        let bitmap = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: bitmap).representation(using: .png, properties: [:]))
        let images = root.appendingPathComponent("images/thread-local", isDirectory: true)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        try png.write(to: images.appendingPathComponent("1.png"))
        let laterImage = NSImage(size: NSSize(width: 2048, height: 2048), flipped: false) { rect in
            NSColor(srgbRed: 0.05, green: 0.1, blue: 1, alpha: 1).setFill()
            rect.fill()
            return true
        }
        let laterBitmap = try XCTUnwrap(laterImage.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let laterPNG = try XCTUnwrap(NSBitmapImageRep(cgImage: laterBitmap).representation(using: .png, properties: [:]))
        for index in 2...32 { try laterPNG.write(to: images.appendingPathComponent("\(index).png")) }
        let source = "# Many local images\n\n"
            + (1...32).map { "![](./images/thread-local/\($0).png)" }.joined(separator: separator) + "\n"
        let original = Data(source.utf8)
        try original.write(to: fixture)
        app.launch()
        app.activate()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.textViews["Document editor"].waitForExistence(timeout: 20))

        func hasVisibleImage() -> Bool {
            guard let rep = NSBitmapImageRep(data: window.screenshot().pngRepresentation),
                  let image = rep.cgImage else { return false }
            var pixels = [UInt8](repeating: 0, count: 64 * 64 * 4)
            let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
                guard let context = CGContext(data: bytes.baseAddress, width: 64, height: 64,
                    bitsPerComponent: 8, bytesPerRow: 64 * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))
                return true
            }
            guard rendered else { return false }
            return stride(from: 0, to: pixels.count, by: 4).filter {
                pixels[$0] > 180 && pixels[$0 + 1] < 100 && pixels[$0 + 2] < 100
            }.count > 160
        }
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in hasVisibleImage() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 20), .completed,
                       "the first local image never replaced its loading placeholder")
        for index in 0..<8 {
            window.coordinate(withNormalizedOffset: CGVector(dx: index.isMultiple(of: 2) ? 0.45 : 0.55, dy: 0.40)).hover()
            XCTAssertTrue(hasVisibleImage(), "hovering must not replace the visible image with a loading placeholder")
        }
        XCTAssertEqual(try Data(contentsOf: fixture), original)
        let capture = XCTAttachment(screenshot: window.screenshot())
        capture.name = separator == "\n" ? "First adjacent-line image after hover" : "First block image after hover"
        capture.lifetime = .keepAlways
        add(capture)
    }

    func testUnterminatedParagraphRendersWithoutChangingSource() throws {
        let text = "An unterminated Markdown paragraph remains visible and keeps every source byte. A native text surface must render this document without needing a final newline or another paragraph to initialize its viewport."
        let original = Data(text.utf8)
        try original.write(to: fixture)
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        let window = app.windows.firstMatch
        XCTAssertTrue(window.textViews["Document editor"].waitForExistence(timeout: 15))
        assertVisibleProse(in: window.scrollViews.firstMatch, window: window)
        XCTAssertEqual(try Data(contentsOf: fixture), original)
    }

    func testPointerLinkOpensInPlaceAndBackReturns() throws {
        let target = root.appendingPathComponent("sibling.md")
        try Data("# Sibling\n\nDestination text.\n".utf8).write(to: target)
        try Data("[Open sibling document](sibling.md)\n".utf8).write(to: fixture)
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        let window = app.windows.firstMatch
        let editor = window.textViews["Document editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        add(XCTAttachment(screenshot: window.screenshot()))
        // The fixture is one body-text line. Aim inside its first word after
        // the 44pt reveal slack and 36pt top inset, using native pointer input.
        editor.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            .withOffset(CGVector(dx: 60, dy: 49)).click()
        // macOS windows expose their caption as title, independently of label.
        // Resolve that title afresh after each document changes the caption.
        let opened = app.windows.matching(NSPredicate(format: "title BEGINSWITH %@", "sibling.md")).firstMatch
        XCTAssertTrue(opened.waitForExistence(timeout: 10),
                      "A real link click must open the sibling in this window without a system error: \(app.windows.debugDescription)")
        XCTAssertEqual(app.windows.count, 1)
        app.typeKey("[", modifierFlags: [.command, .control])
        let returned = app.windows.matching(NSPredicate(format: "title BEGINSWITH %@", fixture.lastPathComponent)).firstMatch
        XCTAssertTrue(returned.waitForExistence(timeout: 10), app.windows.debugDescription)
        add(XCTAttachment(screenshot: returned.screenshot()))
    }

    func testPointerLinkSelectsTheExistingDestinationTab() throws {
        let target = root.appendingPathComponent("already-open.md")
        try Data("# Already open\n\nDestination text.\n".utf8).write(to: target)
        try Data("[Open existing tab](already-open.md)\n".utf8).write(to: fixture)
        app.launchArguments.insert(target.path, at: 0)
        app.launch()
        app.activate()
        func tab(_ name: String, in window: XCUIElement) -> XCUIElement {
            window.tabGroups.firstMatch.descendants(matching: .any).matching(identifier: name).firstMatch
        }
        let initialTab = tab(fixture.lastPathComponent, in: app.windows.firstMatch)
        XCTAssertTrue(initialTab.waitForExistence(timeout: 10), app.windows.debugDescription)
        initialTab.click()
        let origin = app.windows.matching(NSPredicate(format: "title BEGINSWITH %@", fixture.lastPathComponent)).firstMatch
        let editor = origin.textViews["Document editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        editor.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: 60, dy: 49)).click()

        let destination = app.windows.matching(NSPredicate(format: "title BEGINSWITH %@", target.lastPathComponent)).firstMatch
        XCTAssertTrue(destination.waitForExistence(timeout: 10), app.windows.debugDescription)
        let originalTab = tab(fixture.lastPathComponent, in: destination)
        XCTAssertTrue(originalTab.waitForExistence(timeout: 10), destination.debugDescription)
        let capture = XCTAttachment(screenshot: destination.screenshot())
        capture.name = "Existing destination and original tabs"
        capture.lifetime = .keepAlways
        add(capture)
        originalTab.click()
        XCTAssertTrue(editor.waitForExistence(timeout: 10), app.windows.debugDescription)
    }

    func testVerticalTabsInTheForegroundWindow() throws {
        let files = [try XCTUnwrap(fixture), root.appendingPathComponent("Beta.md"), root.appendingPathComponent("Gamma.md")]
        let names = files.map(\.lastPathComponent)
        for file in files {
            try Data(verticalTabSource(file.lastPathComponent).utf8).write(to: file, options: .atomic)
        }
        let preferences = """
        {"hasAnsweredSetup":true,"lastSeenVersion":"999.0.0","restoreSession":true,"defaultMode":"source","autosaveEnabled":false,
         "appearancePreferenceVersion":1,"followsSystemAppearance":false,"themeName":"Paper Light",
         "verticalTabs":{"isOn":true,"side":"left","isCollapsed":false}}
        """
        let support = root.appendingPathComponent("support", isDirectory: true)
        try Data(preferences.utf8).write(to: support.appendingPathComponent("preferences.json"), options: .atomic)
        app.launchArguments.insert(contentsOf: files.dropFirst().map(\.path), at: 0)
        // The layout dump raises background tabs, masking the session's selected tab.
        app.launchEnvironment["DOWNRIGHT_DEBUG_LAYOUT"] = nil
        app.launchEnvironment["DOWNRIGHT_LANGUAGE"] = "en"
        app.launch()
        app.activate()

        let window = app.windows.firstMatch
        let list = window.groups["Vertical tabs"]
        let editor = window.textViews["Markdown source editor"]
        let page = window.scrollViews.containing(.textView, identifier: "Markdown source editor").firstMatch
        waitForVerticalTabs("all documents in one visible list") {
            list.exists && self.verticalTabRows(in: list).count == names.count && page.exists && editor.isHittable
        }
        let order = verticalTabRows(in: list).map(\.label)
        XCTAssertEqual(Set(order), Set(names))
        XCTAssertEqual(app.windows.allElementsBoundByIndex.filter {
            $0.textViews["Markdown source editor"].firstMatch.isHittable
        }.count, 1)
        XCTAssertLessThanOrEqual(list.frame.maxX, page.frame.minX + 1, "The list overlaps the page")
        for name in names {
            XCTAssertFalse(nativeTab(name, in: window).isHittable, "AppKit's tab is still visible: \(name)")
        }
        retainVerticalTabScreenshot(window, "Expanded vertical tabs")

        app.menuBars.menuBarItems["Window"].click()
        let showTabBar = app.menuItems.matching(NSPredicate(format: "title IN %@", ["Show Tab Bar", "Hide Tab Bar"])).firstMatch
        XCTAssertTrue(showTabBar.waitForExistence(timeout: 5))
        XCTAssertFalse(showTabBar.isEnabled, "The Window menu can bring back AppKit's tab bar")
        app.typeKey(.escape, modifierFlags: [])

        let initial = try XCTUnwrap(verticalTabRows(in: list).first(where: \.isSelected)?.label)
        let next = try XCTUnwrap(order.dropLast().first { $0 != initial })
        verticalTabCenter(next, in: list).click()
        assertVerticalTab(next, order: order, list: list, editor: editor)
        retainVerticalTabScreenshot(window, "Another tab selected")

        let expandedWidth = list.frame.width
        // Accessibility reports the centered text column, not the scroll view's edge.
        let expandedPageLeft = page.frame.minX
        let collapse = window.buttons["Collapse Vertical Tabs"].firstMatch
        let expand = window.buttons["Expand Vertical Tabs"].firstMatch
        XCTAssertTrue(collapse.waitForExistence(timeout: 5))
        collapse.click()
        waitForVerticalTabs("the list to become an icon rail") {
            expand.isHittable && list.frame.width < expandedWidth / 2
        }
        XCTAssertLessThanOrEqual(list.frame.maxX, page.frame.minX + 1)
        XCTAssertEqual(verticalTabRows(in: list).map(\.label), order)
        retainVerticalTabScreenshot(window, "Collapsed icon rail")
        verticalTabCenter(initial, in: list).click()
        assertVerticalTab(initial, order: order, list: list, editor: editor)
        expand.click()
        waitForVerticalTabs("the names to regain their space") {
            collapse.isHittable && abs(list.frame.width - expandedWidth) <= 1
        }

        // Restore opens the saved rows in order. Selecting an earlier row
        // makes this fail if restore simply leaves the last one active.
        verticalTabCenter(next, in: list).click()
        assertVerticalTab(next, order: order, list: list, editor: editor)
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        XCTAssertTrue(FileManager.default.fileExists(atPath: support.appendingPathComponent("session.json").path))
        app.launchArguments.removeFirst(files.count)
        app.launch()
        app.activate()
        assertVerticalTab(next, order: order, list: list, editor: editor)
        retainVerticalTabScreenshot(window, "Restored vertical tabs and selected document")

        // Type without refocusing the editor after switching tabs.
        verticalTabCenter(initial, in: list).click()
        assertVerticalTab(initial, order: order, list: list, editor: editor)
        app.typeText("!")
        waitForVerticalTabs("the new tab's editor to receive typing") {
            (editor.value as? String)?.contains("!") == true
        }
        let editedSource = try XCTUnwrap(editor.value as? String)
        verticalTabCenter(next, in: list).click()
        assertVerticalTab(next, order: order, list: list, editor: editor)
        let editedRow = list.buttons[initial].firstMatch
        XCTAssertEqual(editedRow.value as? String, "Edited")

        // The close glyph is a hover-only pointer target. Assistive technology
        // has a separate Close Tab action that would bypass this gesture.
        editor.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).hover()
        let clean = try XCTUnwrap(order.first { $0 != next && $0 != initial })
        let cleanClose = verticalTabCloseTarget(row: list.buttons[clean].firstMatch, list: list, window: window)
        let unhovered = try XCTUnwrap(verticalTabCloseContrast(at: cleanClose.screenPoint, in: window))
        cleanClose.hover()
        waitForVerticalTabs("the close glyph to appear on hover") {
            (self.verticalTabCloseContrast(at: cleanClose.screenPoint, in: window) ?? 0) > unhovered + 0.2
        }
        let close = verticalTabCloseTarget(row: editedRow, list: list, window: window)
        close.hover()
        retainVerticalTabScreenshot(window, "Hovered background tab with its close button")
        close.click()
        let alert = app.dialogs.firstMatch
        let cancel = alert.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        let editedFile = try XCTUnwrap(files.first { $0.lastPathComponent == initial })
        XCTAssertTrue(alert.staticTexts["Save changes to \(editedFile.deletingPathExtension().lastPathComponent)?"].exists)
        XCTAssertTrue(alert.buttons["Save"].exists)
        XCTAssertTrue(alert.buttons["Discard"].exists)
        cancel.click()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        assertVerticalTab(initial, order: order, list: list, editor: editor, source: editedSource)
        XCTAssertEqual(try String(contentsOf: editedFile, encoding: .utf8), verticalTabSource(initial))
        app.typeKey("z", modifierFlags: .command)
        assertVerticalTab(initial, order: order, list: list, editor: editor)

        toggleVerticalTabSetting()
        waitForVerticalTabs("AppKit's tab bar to return") {
            !list.exists && names.allSatisfy { self.nativeTab($0, in: window).isHittable }
        }
        waitForVerticalTabs("the page to take back the list's space") {
            page.frame.minX <= expandedPageLeft - expandedWidth / 2 + 1
        }
        retainVerticalTabScreenshot(window, "Native tab bar after turning off vertical tabs")

        toggleVerticalTabSetting()
        assertVerticalTab(initial, order: order, list: list, editor: editor)
        // Drag the selected bottom row to the upper edge of the first row.
        let last = try XCTUnwrap(order.last)
        let dragged = verticalTabCenter(last, in: list)
        dragged.click()
        assertVerticalTab(last, order: order, list: list, editor: editor)
        let destination = list.buttons[order[0]].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1))
        dragged.click(forDuration: 0.1, thenDragTo: destination)
        assertVerticalTab(last, order: [last] + order.dropLast(), list: list, editor: editor)
        retainVerticalTabScreenshot(window, "Reordered vertical tabs")
    }

    private func verticalTabSource(_ name: String) -> String {
        "# \(name)\n\nSource belonging to \(name).\n"
    }

    private func verticalTabRows(in list: XCUIElement) -> [XCUIElement] {
        list.buttons.matching(identifier: "verticalTabCell").allElementsBoundByAccessibilityElement
            .sorted { $0.frame.minY < $1.frame.minY }
    }

    private func verticalTabCenter(_ name: String, in list: XCUIElement) -> XCUICoordinate {
        list.buttons[name].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    }

    private func nativeTab(_ name: String, in window: XCUIElement) -> XCUIElement {
        window.tabGroups.descendants(matching: .any).matching(identifier: name).firstMatch
    }

    private func assertVerticalTab(
        _ name: String, order: [String], list: XCUIElement, editor: XCUIElement, source: String? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        waitForVerticalTabs("the selected tab and editor for \(name), with rows \(order)", file: file, line: line) {
            guard list.exists, editor.isHittable, editor.value as? String == (source ?? self.verticalTabSource(name))
            else { return false }
            let rows = self.verticalTabRows(in: list)
            return rows.map(\.label) == order && rows.filter(\.isSelected).map(\.label) == [name]
        }
    }

    private func waitForVerticalTabs(
        _ expected: String, file: StaticString = #filePath, line: UInt = #line, until condition: @escaping () -> Bool
    ) {
        let arrived = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [arrived], timeout: 8), .completed, expected, file: file, line: line)
    }

    private func toggleVerticalTabSetting() {
        app.menuBars.menuBarItems["View"].click()
        app.menuItems["Vertical Tabs"].click()
    }

    private func retainVerticalTabScreenshot(_ window: XCUIElement, _ name: String) {
        let capture = XCTAttachment(screenshot: window.screenshot())
        capture.name = name
        capture.lifetime = .keepAlways
        add(capture)
    }

    private func verticalTabCloseTarget(row: XCUIElement, list: XCUIElement, window: XCUIElement) -> XCUICoordinate {
        // The button is centered 24 points from the list's trailing edge.
        window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: list.frame.maxX - window.frame.minX - 24, dy: row.frame.midY - window.frame.minY
        ))
    }

    private func verticalTabCloseContrast(at point: CGPoint, in window: XCUIElement) -> CGFloat? {
        guard let bitmap = NSBitmapImageRep(data: window.screenshot().pngRepresentation), window.frame.width > 0
        else { return nil }
        let scale = CGFloat(bitmap.pixelsWide) / window.frame.width
        let x = Int((point.x - window.frame.minX) * scale)
        let y = Int((point.y - window.frame.minY) * scale)
        let radius = Int(6 * scale)
        var darkest: CGFloat = 1
        var lightest: CGFloat = 0
        for px in (x - radius)...(x + radius) {
            for py in (y - radius)...(y + radius) {
                guard let pixel = bitmap.colorAt(x: px, y: py)?.usingColorSpace(.deviceRGB) else { return nil }
                darkest = min(darkest, pixel.redComponent)
                lightest = max(lightest, pixel.redComponent)
            }
        }
        return lightest - darkest
    }

    func testBundledCLIReopensRunningDocumentAtRequestedLineInReview() throws {
        try writeCLIReviewFixture(to: fixture)
        app.launchArguments += ["--mode", "source"]
        app.launch()
        app.activate()
        let documentWindows = app.windows.matching(NSPredicate(
            format: "title BEGINSWITH %@", fixture.lastPathComponent
        ))
        let window = documentWindows.firstMatch
        XCTAssertTrue(window.textViews["Markdown source editor"].waitForExistence(timeout: 10))
        _ = try waitForScrollPosition(in: window) { $0 < 0.01 }

        try launchCLIReview(for: fixture)
        try assertCLIReview(in: window)
        XCTAssertEqual(documentWindows.count, 1)
    }

    func testBundledCLIOpensNewDocumentInRunningInstanceAtRequestedLineInReview() throws {
        let target = root.appendingPathComponent("Plan #1 café.md")
        try writeCLIReviewFixture(to: target)
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.textViews["Document editor"].waitForExistence(timeout: 10))
        try launchCLIReview(for: target)
        let window = app.windows.matching(NSPredicate(format: "title BEGINSWITH %@", target.lastPathComponent)).firstMatch
        try assertCLIReview(in: window)
        XCTAssertEqual(window.tabGroups.count, 1)
    }

    func testPublicDocumentLinkReopensTheExistingTabAtTheRequestedLine() throws {
        try writeCLIReviewFixture(to: fixture)
        app.launchArguments += ["--mode", "source"]
        app.launch()
        let documentWindows = app.windows.matching(NSPredicate(
            format: "title BEGINSWITH %@", fixture.lastPathComponent
        ))
        let window = documentWindows.firstMatch
        XCTAssertTrue(window.textViews["Markdown source editor"].waitForExistence(timeout: 10))
        _ = try waitForScrollPosition(in: window) { $0 < 0.01 }

        var components = URLComponents()
        components.scheme = "downright"
        components.host = "open"
        components.queryItems = [
            URLQueryItem(name: "path", value: fixture.path),
            URLQueryItem(name: "line", value: "100"),
            URLQueryItem(name: "review", value: "1"),
        ]
        let link = try XCTUnwrap(components.url)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.allowsRunningApplicationSubstitution = false
        let delivered = XCTestExpectation(description: "Launch Services delivered the Downright link")
        NSWorkspace.shared.open([link], withApplicationAt: host, configuration: configuration) { running, error in
            XCTAssertNil(error)
            XCTAssertNotNil(running)
            delivered.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [delivered], timeout: 20), .completed)

        try assertCLIReview(in: window)
        XCTAssertEqual(documentWindows.count, 1)
    }

    private func writeCLIReviewFixture(to url: URL) throws {
        // Put the target at EOF, far below the initial viewport. The blank
        // lines keep it scrollable even with Document reflow enabled.
        let body = (1...49).map { "CLI paragraph \($0).\n\n" }.joined()
        try Data((body + "\n# CLI destination on line 100").utf8).write(to: url)
    }

    private func launchCLIReview(for url: URL) throws {
        let launcher = Process()
        launcher.executableURL = host.appendingPathComponent("Contents/MacOS/down")
        launcher.arguments = [url.path, "--line", "100", "--review"]
        let exited = XCTestExpectation(description: "CLI completed its Launch Services handoff")
        launcher.terminationHandler = { _ in exited.fulfill() }
        try launcher.run()
        defer { if launcher.isRunning { launcher.terminate() } }
        XCTAssertEqual(XCTWaiter.wait(for: [exited], timeout: 20), .completed)
        XCTAssertEqual(launcher.terminationStatus, 0)
    }

    private func assertCLIReview(in window: XCUIElement) throws {
        XCTAssertTrue(window.textViews["Document editor"].waitForExistence(timeout: 10))
        // Review is a floating child window and appears separately in the AX tree.
        let reviewStatus = app.staticTexts.matching(NSPredicate(
            format: "label == %@ OR value == %@", "No open reviews", "No open reviews"
        )).firstMatch
        XCTAssertTrue(reviewStatus.waitForExistence(timeout: 10), app.windows.debugDescription)
        _ = try waitForScrollPosition(in: window) { $0 > 0.9 }
        let capture = XCTAttachment(screenshot: window.screenshot())
        capture.name = "CLI line 100 and Review panel"
        capture.lifetime = .keepAlways
        add(capture)
    }

    func testSourceRendersMixedLineEndingsWithoutChangingTheFile() throws {
        let original = Data(("First row with a lone carriage return\r" +
            "Second row with another lone carriage return\r" +
            "Third row ends in a CRLF separator\r\n" +
            "Fourth row before an intentionally empty row\r\r" +
            "Sixth row has no final separator").utf8)
        try original.write(to: fixture)
        app.launch()
        app.activate()
        let source = app.radioButtons["Source"]
        XCTAssertTrue(source.waitForExistence(timeout: 10))
        source.click()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.textViews["Markdown source editor"].waitForExistence(timeout: 10))
        assertVisibleProse(in: window.scrollViews.firstMatch, window: window)
        let capture = XCTAttachment(screenshot: window.screenshot())
        capture.name = "Source rows with CR and CRLF"
        capture.lifetime = .keepAlways
        add(capture)
        XCTAssertEqual(try Data(contentsOf: fixture), original)
    }

    func testEncodedHeadingLinkSupportsDeepBackAndForward() throws {
        let target = root.appendingPathComponent("my notes.md")
        let paragraphs = (1...100).map { "Paragraph \($0) keeps the destination tall." }.joined(separator: "\n\n")
        try Data(("# Sibling\n\n" + paragraphs + "\n\n## Target\n\nDestination.\n\n" + paragraphs).utf8).write(to: target)
        // Keep the original scrollable too, so both returns expose a native
        // scroll position rather than relying on a missing/hidden scroller.
        let originalBody = (1...40).map { "Original paragraph \($0)." }.joined(separator: "\n\n")
        try Data(("[Open encoded heading](my%20notes.md#target)\n\n" + originalBody).utf8).write(to: fixture)
        app.launch()
        app.activate()
        let initialWindow = app.windows.firstMatch
        let editor = initialWindow.textViews["Document editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        let originalPosition = try waitForScrollPosition(in: initialWindow) { $0 < 0.01 }
        editor.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            .withOffset(CGVector(dx: 60, dy: 49)).click()
        let destination = app.windows.matching(NSPredicate(format: "title BEGINSWITH %@", target.lastPathComponent)).firstMatch
        XCTAssertTrue(destination.waitForExistence(timeout: 10), app.windows.debugDescription)
        // TextKit estimates the unvisited document height, so normalized
        // scrollbar percentages cannot identify a source heading reliably.
        // Check the actual heading near the top of the rendered viewport.
        assertVisibleHeading("Target", in: destination.scrollViews.firstMatch)
        let targetPosition = try waitForScrollPosition(in: destination) { $0 > 0.01 }
        assertVisibleProse(in: destination.scrollViews.firstMatch, window: destination)
        let destinationCapture = XCTAttachment(screenshot: destination.screenshot())
        destinationCapture.lifetime = .keepAlways
        add(destinationCapture)
        app.typeKey("[", modifierFlags: [.command, .control])
        let original = app.windows.matching(NSPredicate(format: "title BEGINSWITH %@", fixture.lastPathComponent)).firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 10), app.windows.debugDescription)
        _ = try waitForScrollPosition(in: original) { abs($0 - originalPosition) < 0.01 }
        app.typeKey("]", modifierFlags: [.command, .control])
        XCTAssertTrue(destination.waitForExistence(timeout: 10), app.windows.debugDescription)
        _ = try waitForScrollPosition(in: destination) { abs($0 - targetPosition) < 0.01 }
        assertVisibleHeading("Target", in: destination.scrollViews.firstMatch)
        app.typeKey("[", modifierFlags: [.command, .control])
        XCTAssertTrue(original.waitForExistence(timeout: 10), app.windows.debugDescription)
        _ = try waitForScrollPosition(in: original) { abs($0 - originalPosition) < 0.01 }
        XCTAssertEqual(app.windows.count, 1)
    }

    func testDeletingAccidentalSpaceClosesWithoutSavePrompt() throws {
        try assertAccidentalSpaceClosesCleanly(inSourceMode: false)
    }

    func testDeletingAccidentalSpaceInSourceClosesWithoutSavePrompt() throws {
        try assertAccidentalSpaceClosesCleanly(inSourceMode: true)
    }

    private func assertAccidentalSpaceClosesCleanly(inSourceMode: Bool) throws {
        try Data("[Sibling document](sibling.md)\n".utf8).write(to: fixture)
        let original = try Data(contentsOf: fixture)
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        let mode = app.radioButtons[inSourceMode ? "Source" : "Document"]
        XCTAssertTrue(mode.waitForExistence(timeout: 15))
        mode.click()
        let editor = app.windows.firstMatch.textViews[inSourceMode ? "Markdown source editor" : "Document editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.click()
        editor.typeKey(.home, modifierFlags: .command)
        editor.typeText(" ")
        editor.typeKey(.delete, modifierFlags: [])
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(app.windows["Downright"].waitForExistence(timeout: 10),
                      "Returning to the saved text must close without a Save/Discard prompt")
        XCTAssertEqual(try Data(contentsOf: fixture), original)
    }

    func testLastDocumentClosePreferences() throws {
        for behavior in ["showStartWindow", "doNothing", "quit"] {
            let preferences = "{\"hasAnsweredSetup\":true,\"lastSeenVersion\":\"999.0.0\",\"restoreSession\":false,\"lastDocumentCloseBehavior\":\"\(behavior)\"}"
            try Data(preferences.utf8).write(to: root.appendingPathComponent("support/preferences.json"))
            app.launch()
            app.activate()
            XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 15))
            app.typeKey("w", modifierFlags: .command)
            switch behavior {
            case "showStartWindow":
                XCTAssertTrue(app.windows["Downright"].waitForExistence(timeout: 10))
            case "doNothing":
                let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == 0"), object: app.windows)
                XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 10), .completed)
                XCTAssertNotEqual(app.state, .notRunning)
            default:
                XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
            }
            app.terminate()
        }
    }

    func testReviewKeepsOneExternalPassageAndRestoresAnother() throws {
        let original = "First.\n\nSecond.\n"
        let incoming = "New first.\n\nNew second.\n"
        try Data(original.utf8).write(to: fixture, options: .atomic)
        app.launch()
        app.activate()
        let editor = app.windows.firstMatch.textViews["Document editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        try Data(incoming.utf8).write(to: fixture, options: .atomic)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            editor.value as? String == incoming
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 10), .completed)
        app.menuBars.menuBarItems["Navigate"].click()
        app.menuItems["Review Changes"].click()
        let keep = app.buttons["Keep"]
        XCTAssertTrue(keep.waitForExistence(timeout: 10))
        app.typeKey(.downArrow, modifierFlags: [.option, .shift])
        XCTAssertTrue(app.staticTexts["Change 2 of 2"].waitForExistence(timeout: 5))
        keep.click()
        XCTAssertTrue(app.staticTexts["Change 1 of 1"].waitForExistence(timeout: 5))
        XCTAssertEqual(try Data(contentsOf: fixture), Data(incoming.utf8))
        app.buttons["Restore"].click()
        XCTAssertEqual(editor.value as? String, "First.\n\nNew second.\n")
        editor.click()
        editor.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, incoming)
    }

    func testKeepMineAfterUndoSavesTheVisibleVersion() throws {
        let original = Data("Original paragraph.\n".utf8)
        try original.write(to: fixture, options: .atomic)
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))

        let source = app.radioButtons["Source"]
        XCTAssertTrue(source.waitForExistence(timeout: 15))
        source.click()
        let editor = app.windows.firstMatch.textViews["Markdown source editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.click()
        editor.typeText("!")
        try Data("An external rewrite.\n".utf8).write(to: fixture, options: .atomic)

        let keepMine = app.buttons["Keep Mine"]
        XCTAssertTrue(keepMine.waitForExistence(timeout: 10))
        editor.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, "Original paragraph.\n")
        keepMine.click()

        XCTAssertTrue(keepMine.waitForNonExistence(timeout: 10))
        XCTAssertEqual(try Data(contentsOf: fixture), original)
    }

    func testTidyRefreshesThePreviewBeforeApplyingAnExternalRevision() throws {
        let original = "Tidy this line. \n"
        let incoming = "External preface.\n" + original
        try Data(original.utf8).write(to: fixture)
        app.launch()
        app.activate()
        let window = app.windows.firstMatch
        let source = app.radioButtons["Source"]
        XCTAssertTrue(source.waitForExistence(timeout: 15))
        source.click()
        let editor = window.textViews["Markdown source editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        app.menuBars.menuBarItems["Document"].click()
        app.menuItems["Tidy Document…"].click()
        let apply = window.sheets.buttons["Apply 1 Change"]
        XCTAssertTrue(apply.waitForExistence(timeout: 5))
        try Data(incoming.utf8).write(to: fixture, options: .atomic)
        let reloaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            editor.value as? String == incoming
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [reloaded], timeout: 10), .completed)
        apply.click()
        let refreshed = window.sheets.staticTexts.matching(NSPredicate(
            format: "value CONTAINS %@", "Review the updated preview"
        )).firstMatch
        XCTAssertTrue(refreshed.waitForExistence(timeout: 5))
        XCTAssertEqual(editor.value as? String, incoming)
        apply.click()
        XCTAssertTrue(apply.waitForNonExistence(timeout: 5))
        XCTAssertEqual(editor.value as? String, "External preface.\nTidy this line.\n")
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, incoming)
    }

    func testEditTableSourceSelectsTheOriginalTable() throws {
        try assertEditTableSource(discardDraft: false)
    }

    func testEditTableSourceConfirmsDiscardingADraft() throws {
        try assertEditTableSource(discardDraft: true)
    }

    private func assertEditTableSource(discardDraft: Bool) throws {
        let text = "| Name | Count |\n| :--- | ---: |\n| Ada | 3 |\n\nKeep this paragraph.\n"
        let table = try XCTUnwrap(MarkdownParser.parse(text).root.children.first)
        try Data(text.utf8).write(to: fixture)
        app.launch()
        app.activate()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.textViews["Document editor"].waitForExistence(timeout: 15))
        app.menuBars.menuBarItems["Document"].click()
        app.menuItems["Edit Table…"].click()
        let source = app.buttons["Edit table source"]
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        if discardDraft { app.buttons["Add Row"].click() }
        source.click()
        if discardDraft {
            let discard = window.sheets["alert"].buttons["Discard Changes"]
            XCTAssertTrue(discard.waitForExistence(timeout: 5))
            discard.click()
        }
        XCTAssertTrue(source.waitForNonExistence(timeout: 10))
        let editor = window.textViews["Markdown source editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertEqual(editor.value as? String, text)
        XCTAssertEqual(try Data(contentsOf: fixture), Data(text.utf8))
        app.menuBars.menuBarItems["Edit"].click()
        let undo = app.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", "Undo")).firstMatch
        XCTAssertTrue(undo.exists)
        XCTAssertFalse(undo.isEnabled)
        app.typeKey(.escape, modifierFlags: [])
        app.typeText("replacement")
        XCTAssertEqual(editor.value as? String,
                       (text as NSString).replacingCharacters(in: table.range, with: "replacement"))
    }

    func testMatchingExternalSaveMakesUndoPromptToSaveOnClose() throws {
        let original = "Original paragraph.\n"
        try Data(original.utf8).write(to: fixture, options: .atomic)
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))

        let source = app.radioButtons["Source"]
        XCTAssertTrue(source.waitForExistence(timeout: 15))
        source.click()
        let editor = app.windows.firstMatch.textViews["Markdown source editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.click()
        editor.typeText("!")
        let edited = try XCTUnwrap(editor.value as? String)
        XCTAssertNotEqual(edited, original)

        try Data("A different external version.\n".utf8).write(to: fixture, options: .atomic)
        let keepMine = app.buttons["Keep Mine"]
        XCTAssertTrue(keepMine.waitForExistence(timeout: 10))
        try Data(edited.utf8).write(to: fixture, options: .atomic)
        XCTAssertTrue(keepMine.waitForNonExistence(timeout: 10), "The matching version should resolve the conflict")

        editor.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, original)
        app.typeKey("w", modifierFlags: .command)
        let save = app.dialogs.buttons["Save"]
        XCTAssertTrue(save.waitForExistence(timeout: 10), "Undo restored text that now differs from disk")
        save.click()
        XCTAssertTrue(app.windows["Downright"].waitForExistence(timeout: 10))
        XCTAssertEqual(try Data(contentsOf: fixture), Data(original.utf8))

        app.terminate()
        app.launch()
        app.activate()
        XCTAssertTrue(source.waitForExistence(timeout: 15))
        source.click()
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, original)
    }

    func testClickingTheDocumentNameOpensTheFilePathMenu() throws {
        app.launch()
        app.activate()
        let proxy = app.windows.firstMatch.buttons["Document path"]
        XCTAssertTrue(proxy.waitForExistence(timeout: 15))

        // Click into the first line of the document title, beyond the proxy button.
        proxy.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
            .withOffset(CGVector(dx: 20, dy: -5)).click()
        XCTAssertTrue(app.menuItems["Copy File Path"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.menuItems["Copy File Name"].exists)
        app.typeKey(.escape, modifierFlags: [])
    }

    func testSIGTERMAsksAboutEditsAndRestoresTheOpenDocuments() throws {
        let original = "Original paragraph.\n"
        try Data(original.utf8).write(to: fixture, options: .atomic)
        let sibling = root.appendingPathComponent("Second document.md")
        try Data("# Second document\n".utf8).write(to: sibling, options: .atomic)
        let support = root.appendingPathComponent("support", isDirectory: true)
        let preferences = #"{"hasAnsweredSetup":true,"lastSeenVersion":"999.0.0","restoreSession":true,"defaultMode":"live","autosaveEnabled":false}"#
        try Data(preferences.utf8).write(to: support.appendingPathComponent("preferences.json"), options: .atomic)
        app.launchArguments.insert(sibling.path, at: 0)
        // The layout dump raises every window it opens, which hides the restored tab selection.
        app.launchEnvironment["DOWNRIGHT_DEBUG_LAYOUT"] = nil
        app.launch()
        app.activate()

        let front = app.windows.matching(NSPredicate(format: "title BEGINSWITH %@", fixture.lastPathComponent)).firstMatch
        XCTAssertTrue(front.waitForExistence(timeout: 15))
        let source = app.radioButtons["Source"]
        XCTAssertTrue(source.waitForExistence(timeout: 15))
        source.click()
        let editor = app.windows.firstMatch.textViews["Markdown source editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.click()
        editor.typeText("!")
        let edited = try XCTUnwrap(editor.value as? String)
        XCTAssertNotEqual(edited, original)

        try signalTestHostToQuit()
        let cancel = app.dialogs.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10), "SIGTERM must ask before discarding a dirty buffer")
        cancel.click()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, edited)
        XCTAssertEqual(try Data(contentsOf: fixture), Data(original.utf8))

        try signalTestHostToQuit()
        let save = app.dialogs.buttons["Save"]
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        save.click()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 15))
        XCTAssertEqual(try String(contentsOf: fixture, encoding: .utf8), edited)

        struct RestoredWindow: Decodable {
            let path: String
            let frame: String
            let tabGroup: Int?
            let tabOrder: Int?
            let selectedTab: Bool?
        }
        let session = try Data(contentsOf: support.appendingPathComponent("session.json"))
        let records = try JSONDecoder().decode([RestoredWindow].self, from: session)
        let fixtureRecord = try XCTUnwrap(records.first { $0.path == fixture.resolvingSymlinksInPath().path })
        let siblingRecord = try XCTUnwrap(records.first { $0.path == sibling.resolvingSymlinksInPath().path })
        XCTAssertFalse(NSRectFromString(fixtureRecord.frame).isEmpty)
        XCTAssertNotNil(fixtureRecord.tabGroup)
        XCTAssertEqual(fixtureRecord.tabGroup, siblingRecord.tabGroup)
        XCTAssertNotEqual(fixtureRecord.tabOrder, siblingRecord.tabOrder)
        XCTAssertEqual(fixtureRecord.selectedTab, true)

        app.launchArguments.removeFirst(2)
        app.launch()
        app.activate()
        let restored = app.windows.matching(NSPredicate(format: "title BEGINSWITH %@", fixture.lastPathComponent)).firstMatch
        XCTAssertTrue(restored.waitForExistence(timeout: 15))
        let restoredTab = restored.tabGroups.firstMatch.descendants(matching: .any)
            .matching(identifier: sibling.lastPathComponent).firstMatch
        XCTAssertTrue(restoredTab.waitForExistence(timeout: 10))
        source.click()
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.click()
        editor.typeText("discard me")
        XCTAssertNotEqual(editor.value as? String, edited)
        try signalTestHostToQuit()
        let discard = app.dialogs.buttons["Discard"]
        XCTAssertTrue(discard.waitForExistence(timeout: 10))
        discard.click()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 15))
        XCTAssertEqual(try String(contentsOf: fixture, encoding: .utf8), edited)
    }

    private func signalTestHostToQuit() throws {
        let path = try XCTUnwrap(Bundle(url: host)?.executableURL).resolvingSymlinksInPath()
        let matches = NSWorkspace.shared.runningApplications.filter {
            $0.executableURL?.resolvingSymlinksInPath() == path
        }
        let process = try XCTUnwrap(matches.count == 1 ? matches.first : nil, "Expected one exact test host")
        XCTAssertEqual(kill(process.processIdentifier, SIGTERM), 0)
    }

    func testActivatedBundleRendersAndKeepsSourceEditingLive() throws {
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        add(XCTAttachment(screenshot: window.screenshot()))

        let rendered = app.radioButtons["Document"]
        let source = app.radioButtons["Source"]
        XCTAssertTrue(rendered.waitForExistence(timeout: 10), "the real toolbar never exposed Document mode")
        XCTAssertTrue(source.waitForExistence(timeout: 10), "the real toolbar never exposed Source mode")

        assertVisibleProse(in: window.scrollViews.firstMatch, window: window)

        source.click()
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10), "Source mode did not expose an editable text view")
        editor.click()
        editor.typeText("!")
        editor.typeKey("z", modifierFlags: .command)
        rendered.click()

        XCTAssertTrue(rendered.isSelected || rendered.value as? String == "Selected")
        add(XCTAttachment(screenshot: window.screenshot()))
    }

    func testTypingAwayFromAFindResultKeepsTheViewportWithFindOpenAndClosed() throws {
        let paragraphs = (1...100).map { "Paragraph \($0) is ordinary document text." }
        let text = (["# Find viewport"] + paragraphs + ["The blue lighthouse is here."]).joined(separator: "\n\n")
        try Data(text.utf8).write(to: fixture)
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        let window = app.windows.firstMatch
        let editor = window.textViews["Document editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 15))

        app.typeKey("f", modifierFlags: .command)
        let closeFind = window.buttons["Close find bar"]
        XCTAssertTrue(closeFind.waitForExistence(timeout: 10))
        app.typeText("lighthouse")
        _ = try waitForScrollPosition(in: window) { $0 > 0.8 }

        let pane = window.scrollViews.firstMatch
        func typeAtTopOfDocument(_ text: String) throws {
            app.menuBars.menuBarItems["Navigate"].click()
            app.menuItems["Top of Document"].click()
            _ = try waitForScrollPosition(in: window) { $0 < 0.2 }
            // Place the caret in the visible paragraph before typing.
            pane.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).click()
            app.typeText(text)
            XCTAssertTrue((editor.value as? String)?.contains(text) == true)
            let jump = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let scroller = pane.scrollBars.firstMatch
                guard scroller.exists, let position = self.scrollFraction(scroller.value) else { return false }
                return position >= 0.2
            }, object: nil)
            jump.isInverted = true
            XCTAssertEqual(XCTWaiter.wait(for: [jump], timeout: 1), .completed,
                           "Typing returned the viewport to the distant Find result")
        }

        try typeAtTopOfDocument("openedmarker")
        closeFind.click()
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !closeFind.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
        try typeAtTopOfDocument("closedmarker")

        app.typeKey("g", modifierFlags: .command)
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            guard let image = NSBitmapImageRep(data: pane.screenshot().pngRepresentation)?.cgImage else { return false }
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            guard (try? handler.perform([request])) != nil else { return false }
            return request.results?.contains {
                $0.topCandidates(1).first?.string.localizedCaseInsensitiveContains("lighthouse") == true
            } == true
        }, object: nil)
        let arrived = XCTWaiter.wait(for: [visible], timeout: 10)
        add(XCTAttachment(screenshot: pane.screenshot()))
        XCTAssertEqual(arrived, .completed, "Find Next did not bring the matching sentence into the visible editor")
    }

    func testWheelAfterTypingMovesTheForegroundEditorAndKeepsItsDestination() throws {
        let paragraphs = (1...100).map { "Paragraph \($0) is ordinary document text." }
        try Data(paragraphs.joined(separator: "\n\n").utf8).write(to: fixture)
        app.launch()
        app.activate()
        let window = app.windows.firstMatch
        let editor = window.textViews["Document editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        let pane = window.scrollViews.firstMatch
        let point = pane.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
        let start = try waitForScrollPosition(in: window) { $0 < 0.02 }
        point.click()
        app.typeText("firstmarker")
        point.scroll(byDeltaX: 0, deltaY: -440)
        _ = try waitForScrollPosition(in: window) { $0 > start + 0.03 }
        let scroller = pane.scrollBars.firstMatch
        let returned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.scrollFraction(scroller.value).map { $0 <= start + 0.01 } ?? false
        }, object: nil)
        returned.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [returned], timeout: 1), .completed)
        point.click()
        app.typeText("secondmarker")
        let source = try XCTUnwrap(editor.value as? String)
        let lines = source.components(separatedBy: "\n\n")
        let first = try XCTUnwrap(lines.firstIndex { $0.contains("firstmarker") })
        let second = try XCTUnwrap(lines.firstIndex { $0.contains("secondmarker") })
        XCTAssertGreaterThan(second, first)
        XCTAssertEqual(source.replacingOccurrences(of: "firstmarker", with: "").replacingOccurrences(of: "secondmarker", with: ""),
                       paragraphs.joined(separator: "\n\n"))
    }

    func testNewDocumentCanBeNamedAfterChangingDirectory() throws {
        let folder = root.appendingPathComponent("New documents", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let destination = folder.appendingPathComponent("Test.md")
        app.launchArguments.removeFirst() // Start with the welcome window, without an open file.
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 15))

        app.typeKey("n", modifierFlags: .command)
        let panel = app.dialogs["save-panel"]
        let create = panel.buttons["OKButton"]
        XCTAssertTrue(create.waitForExistence(timeout: 10), "New Document did not open a save panel")
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(folder.path)
        app.typeKey(.return, modifierFlags: [])

        let name = panel.textFields["saveAsNameTextField"]
        let nameReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"),
            object: name
        )
        XCTAssertEqual(XCTWaiter.wait(for: [nameReady], timeout: 10), .completed,
                       "The name field did not accept input after changing folders")
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("Test.md")
        XCTAssertEqual(name.value as? String, "Test.md")
        create.click()

        XCTAssertTrue(waitForFile(destination, timeout: 15))
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "# Test\n\n")
        XCTAssertTrue(app.textViews["Document editor"].waitForExistence(timeout: 10),
                      "Downright did not open the new document")
    }

    func testHTMLExportThroughSavePanelPreservesEditedMarkdown() throws {
        let original = try Data(contentsOf: fixture)
        let edited = "# Export acceptance current buffer\n\n[Next section](sibling.md#details)\n"
        let destination = root.appendingPathComponent("activated-fixture.html")

        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        let source = app.radioButtons["Source"]
        XCTAssertTrue(source.waitForExistence(timeout: 10))
        source.click()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.click()
        editor.typeKey("a", modifierFlags: .command)
        editor.typeText(edited)
        XCTAssertEqual(editor.value as? String, edited)

        // Exercise the actual command and NSSavePanel, including its enabled
        // Save action. A disabled panel must fail this test rather than being
        // bypassed through the exporter or a direct write.
        app.typeKey("e", modifierFlags: [.command, .control])
        let savePanel = app.dialogs["save-panel"]
        let save = savePanel.buttons["OKButton"]
        XCTAssertTrue(save.waitForExistence(timeout: 10), "Export HTML did not open a save panel")
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(root.path)
        app.typeKey(.return, modifierFlags: [])
        let saveEnabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"),
            object: save
        )
        XCTAssertEqual(XCTWaiter.wait(for: [saveEnabled], timeout: 10), .completed,
                       "Save never became enabled after choosing the export folder")
        save.click()
        XCTAssertTrue(waitForFile(destination, timeout: 15), "the save panel did not create the HTML export")
        let html = try String(contentsOf: destination, encoding: .utf8)
        XCTAssertTrue(html.contains(">Export acceptance current buffer</h1>"))
        XCTAssertTrue(html.contains("href=\"sibling.html#details\""))
        XCTAssertEqual(editor.value as? String, edited, "export changed the source buffer")

        // Occlusion autosave may legitimately persist the edit while the panel
        // is open. Both generations remain Markdown; export must never write
        // HTML or its rewritten sibling link back to the source document.
        let sourceBytes = try Data(contentsOf: fixture)
        XCTAssertTrue(sourceBytes == original || sourceBytes == Data(edited.utf8),
                      "export rewrote the source file beyond the user's edit")
        add(XCTAttachment(screenshot: window.screenshot()))
    }

    func testSplitViewCreatesTwoInteractiveDocumentPanes() throws {
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))

        let windowMenu = app.menuBars.menuBarItems["Window"]
        XCTAssertTrue(windowMenu.waitForExistence(timeout: 10), "the Window menu was not built")
        windowMenu.click()
        let splitView = app.menuItems["Split View"]
        XCTAssertTrue(splitView.waitForExistence(timeout: 10), "the split-view command is missing")
        XCTAssertTrue(splitView.isEnabled, "the split-view command is disabled for a document")
        splitView.click()

        let editors = window.textViews.matching(identifier: "Document editor")
        XCTAssertEqual(editors.count, 2, "split view did not expose two document editors")
        let left = editors.element(boundBy: 0)
        let right = editors.element(boundBy: 1)
        XCTAssertTrue(left.isHittable)
        XCTAssertTrue(right.isHittable)
        XCTAssertLessThan(left.frame.midX, right.frame.midX)
        for pane in window.scrollViews.allElementsBoundByIndex {
            assertVisibleProse(in: pane, window: window)
        }
        let splitScreenshot = XCTAttachment(screenshot: window.screenshot())
        splitScreenshot.lifetime = .keepAlways
        add(splitScreenshot)

        right.click()
        right.typeText("!")

        windowMenu.click()
        app.menuItems["Split View"].click()
        XCTAssertEqual(window.textViews.matching(identifier: "Document editor").count, 1)
        let survivingValue = window.textViews["Document editor"].value as? String
        XCTAssertTrue(survivingValue?.contains("!") == true)
    }

    /// Reddit report: with Find open and Tasks mounted, the Front Matter
    /// panel drew its new-field type popup over its Add Field button. The
    /// SwiftPM geometry test cannot capture native controls over glass, so this
    /// drives the packaged app with real input and keeps a screen capture.
    func testFrontMatterAddFormStaysUsableOverTasksAndFind() throws {
        let original = Data("---\nkind: notes\nupdated: 2026-01-01\n---\n\n# Notes\n\n- [ ] First task\n- [ ] Second task\n".utf8)
        try original.write(to: fixture)
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        let window = app.windows.firstMatch
        XCTAssertTrue(window.textViews["Document editor"].waitForExistence(timeout: 15))

        app.typeKey("f", modifierFlags: .command)
        app.typeKey("3", modifierFlags: [.command, .option, .shift])
        let documentMenu = app.menuBars.menuBarItems["Document"]
        XCTAssertTrue(documentMenu.waitForExistence(timeout: 10), "the Document menu was not built")
        documentMenu.click()
        let frontMatter = app.menuItems["Front Matter"]
        XCTAssertTrue(frontMatter.waitForExistence(timeout: 10), "the Front Matter command is missing")
        frontMatter.click()

        // The floating panel is its own child window in the AX tree.
        let type = app.popUpButtons["New field type"]
        let addField = app.buttons["Add front matter field"]
        XCTAssertTrue(type.waitForExistence(timeout: 10), app.windows.debugDescription)
        XCTAssertTrue(addField.waitForExistence(timeout: 10), app.windows.debugDescription)

        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = "Front Matter over Tasks with Find"
        capture.lifetime = .keepAlways
        add(capture)

        let typeFrame = type.frame, addFrame = addField.frame
        XCTAssertGreaterThan(typeFrame.height, 0)
        XCTAssertGreaterThan(addFrame.height, 0)
        XCTAssertFalse(typeFrame.insetBy(dx: 0.5, dy: 0.5).intersects(addFrame.insetBy(dx: 0.5, dy: 0.5)),
                       "type \(typeFrame) overlaps Add Field \(addFrame)")
        XCTAssertTrue(typeFrame.minY >= addFrame.maxY - 0.5 || addFrame.minY >= typeFrame.maxY - 0.5,
                      "type \(typeFrame) and Add Field \(addFrame) share a row")
        XCTAssertTrue(type.isHittable, "the type popup is covered: \(typeFrame)")
        XCTAssertTrue(addField.isHittable, "Add Field is covered: \(addFrame)")
        // Real pointer input reaches each control on its own.
        type.click()
        let menu = app.menuItems["Boolean"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "clicking the type popup did not open its menu")
        app.typeKey(.escape, modifierFlags: [])
        addField.hover()
        XCTAssertTrue(addField.isHittable)
        XCTAssertEqual(try Data(contentsOf: fixture), original)
    }

    /// Release-only smoke coverage for the path that previously crashed:
    /// launch a production-configured app built as an older version, invoke
    /// the real menu command, let Sparkle drive the custom panel through its
    /// result transition, then dismiss without installing anything.
    func testProductionUpdaterCheckDoesNotCrash() throws {
        guard isProductionUpdaterSmoke else {
            throw XCTSkip("production updater smoke requires the production host bundle")
        }

        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))

        let applicationMenu = app.menuBars.menuBarItems["Downright"]
        XCTAssertTrue(applicationMenu.waitForExistence(timeout: 10), "the application menu was not built")
        applicationMenu.click()

        let checkForUpdates = app.menuItems["Check for Updates…"]
        XCTAssertTrue(checkForUpdates.waitForExistence(timeout: 10), "the updater menu command is missing")
        XCTAssertTrue(checkForUpdates.isEnabled, "the production updater command is disabled")
        checkForUpdates.click()

        let updatesWindow = app.windows["Updates"]
        XCTAssertTrue(updatesWindow.waitForExistence(timeout: 30), "the updater panel never appeared")
        add(XCTAttachment(screenshot: updatesWindow.screenshot()))

        // The public feed should offer an update because this smoke bundle is
        // deliberately built with a lower version. Accept a no-update result
        // too: it still exercises the same footer rebuild and proves the app
        // survives a healthy, already-current channel.
        guard let dismissButton = waitForButton(
            in: updatesWindow,
            titles: ["Later", "OK", "Cancel", "Cancel Download"],
            timeout: 30
        ) else {
            add(XCTAttachment(screenshot: updatesWindow.screenshot()))
            XCTFail("the updater panel exposed no safe dismissal action")
            return
        }
        dismissButton.click()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5), "the app stopped after the updater check")
    }

    func testStarSuggestionKeepsTypingFocusAndRetiresAfterPointerDismissal() throws {
        try seedStarSuggestion(theme: "Paper Light", foregroundSeconds: 580)
        let original = try Data(contentsOf: fixture)
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        let editor = app.textViews["Document editor"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        let dismiss = app.buttons["Dismiss GitHub star suggestion"].firstMatch
        editor.click()
        // Cross a sampling deadline with real keyboard input. The notification
        // must wait for idle rather than appearing during an editing gesture.
        for _ in 0..<8 {
            app.typeText("x")
            RunLoop.current.run(until: Date().addingTimeInterval(0.75))
        }
        XCTAssertFalse(dismiss.exists, "the suggestion interrupted typing")
        let editorFrame = editor.frame
        XCTAssertTrue(dismiss.waitForExistence(timeout: 20))
        XCTAssertEqual(editor.frame, editorFrame, "the suggestion reflowed the document")
        retainStarSuggestionScreenshot("GitHub suggestion — Paper Light")
        // App-level typing does not click/refocus the editor, so this exercises
        // the responder preserved across the notification's actual arrival.
        app.typeText("focus-stays-here")
        XCTAssertTrue((editor.value as? String)?.contains("focus-stays-here") == true)
        XCTAssertEqual(try Data(contentsOf: fixture), original)
        dismiss.click()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 5))
        try assertStarSuggestionRetired()

        app.terminate()
        app.launch()
        app.activate()
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        let returned = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true"), object: dismiss
        )
        returned.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [returned], timeout: 11), .completed,
                       "an answered suggestion returned after relaunch")
        try assertStarSuggestionRetired()
    }

    func testStarSuggestionFitsNarrowWindowAndEscapeInDarkAppearance() throws {
        // Leave time to resize before eligibility, while keeping the first
        // observation and the next five-second tick inside the 20-second wait.
        try seedStarSuggestion(theme: "Warm Dark", foregroundSeconds: 590)
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        let window = app.windows.matching(
            NSPredicate(format: "title BEGINSWITH %@", fixture.lastPathComponent)
        ).firstMatch
        XCTAssertTrue(window.textViews["Document editor"].waitForExistence(timeout: 15))
        let dismiss = app.buttons["Dismiss GitHub star suggestion"].firstMatch
        let originalWidth = window.frame.width
        let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1))
            .withOffset(CGVector(dx: -4, dy: -4))
        corner.press(forDuration: 0.1, thenDragTo: corner.withOffset(CGVector(dx: -350, dy: -80)))
        XCTAssertLessThan(window.frame.width, originalWidth)
        XCTAssertTrue(dismiss.waitForExistence(timeout: 20))
        XCTAssertTrue(dismiss.isHittable)
        XCTAssertTrue(window.frame.contains(CGPoint(x: dismiss.frame.midX, y: dismiss.frame.midY)))
        retainStarSuggestionScreenshot("GitHub suggestion — Warm Dark after resize")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 5))
        try assertStarSuggestionRetired()
    }

    func testStarSuggestionOutsideClickDismissesAndKeepsTheEditorClickLive() throws {
        try seedStarSuggestion(theme: "Paper Light")
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        let editor = app.textViews["Document editor"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        let dismiss = app.buttons["Dismiss GitHub star suggestion"].firstMatch
        XCTAssertTrue(dismiss.waitForExistence(timeout: 20))
        editor.click()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 5))
        app.typeText("outside-click-kept")
        XCTAssertTrue((editor.value as? String)?.contains("outside-click-kept") == true)
        try assertStarSuggestionRetired()
    }

    private func seedStarSuggestion(theme: String, foregroundSeconds: Int = 600) throws {
        let support = try XCTUnwrap(app.launchEnvironment["DOWNRIGHT_SUPPORT_DIRECTORY"])
        let preferencesFile = URL(fileURLWithPath: support).appendingPathComponent("preferences.json")
        var preferences = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: preferencesFile)) as? [String: Any]
        )
        preferences["appearancePreferenceVersion"] = 1
        preferences["followsSystemAppearance"] = false
        preferences["themeName"] = theme
        // The fixture's real successful open supplies the fifth open. No
        // runtime switch bypasses production eligibility or input-idle rules.
        let usage: [String: Any] = [
            "documentOpens": 4, "foregroundSeconds": foregroundSeconds, "hasBeenOffered": false,
        ]
        preferences["starPrompt"] = usage
        try JSONSerialization.data(withJSONObject: preferences).write(to: preferencesFile, options: .atomic)
    }

    private func assertStarSuggestionRetired(file: StaticString = #filePath, line: UInt = #line) throws {
        let support = try XCTUnwrap(app.launchEnvironment["DOWNRIGHT_SUPPORT_DIRECTORY"])
        let preferencesFile = URL(fileURLWithPath: support).appendingPathComponent("preferences.json")
        let preferences = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: preferencesFile)) as? [String: Any]
        )
        let usage = try XCTUnwrap(preferences["starPrompt"] as? [String: Any])
        XCTAssertEqual(usage["documentOpens"] as? Int, 5, file: file, line: line)
        XCTAssertEqual(usage["hasBeenOffered"] as? Bool, true, file: file, line: line)
    }

    private func retainStarSuggestionScreenshot(_ name: String) {
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = name
        capture.lifetime = .keepAlways
        add(capture)
    }

    private func assertVisibleHeading(_ heading: String, in pane: XCUIElement,
                                      file: StaticString = #filePath, line: UInt = #line) {
        // Read the actual line under a native pointer at the navigation's
        // 36pt top inset. A source value or estimated scrollbar fraction
        // cannot establish which heading occupies this screen position.
        let pasteboard = NSPasteboard.general
        var savedItems: [NSPasteboardItem] = []
        for original in pasteboard.pasteboardItems ?? [] {
            let saved = NSPasteboardItem()
            for type in original.types {
                if let data = original.data(forType: type) { saved.setData(data, forType: type) }
            }
            savedItems.append(saved)
        }
        defer {
            pasteboard.clearContents()
            pasteboard.writeObjects(savedItems)
        }
        let editor = pane.textViews["Document editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10), file: file, line: line)
        let columnX = editor.frame.minX - pane.frame.minX + 60
        pane.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            .withOffset(CGVector(dx: columnX, dy: 49)).click()
        app.typeKey(.leftArrow, modifierFlags: [.command])
        app.typeKey(.rightArrow, modifierFlags: [.command, .shift])
        pasteboard.clearContents()
        app.typeKey("c", modifierFlags: [.command])
        var observed = "No copied text"
        let expected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let text = pasteboard.string(forType: .string) else { return false }
            observed = text
            return text.trimmingCharacters(in: CharacterSet(charactersIn: "# \t\n")) == heading
        }, object: nil)
        let result = XCTWaiter.wait(for: [expected], timeout: 10)
        let attachment = XCTAttachment(screenshot: pane.screenshot())
        attachment.name = "Viewport heading: " + heading
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertEqual(result, .completed,
                       "Expected heading \(heading) at the top of the viewport; native line copy returned \(observed)",
                       file: file, line: line)
    }

    private func assertVisibleProse(in pane: XCUIElement, window: XCUIElement,
                                    file: StaticString = #filePath, line: UInt = #line) {
        // WindowServer pixels are the acceptance surface. A nonempty source
        // accessibility value or cacheDisplay PNG also passes for a blank pane.
        // Exclude the margin controls, toolbar, scrollbar and bottom chrome.
        var lastScreenshot: XCUIScreenshot?
        var edgeCount = 0
        let expected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let screenshot = window.screenshot()
            lastScreenshot = screenshot
            guard let bitmap = NSBitmapImageRep(data: screenshot.pngRepresentation),
                  let image = bitmap.cgImage, window.frame.width > 0 else { return false }
            let scale = CGFloat(image.width) / window.frame.width
            let viewport = pane.frame.intersection(window.frame)
            let crop = CGRect(x: (viewport.minX - window.frame.minX + viewport.width * 0.20) * scale,
                              y: (viewport.minY - window.frame.minY + 24) * scale,
                              width: viewport.width * 0.60 * scale,
                              height: max(0, viewport.height - 48) * scale).integral
            guard crop.width > 2, crop.height > 2, let prose = image.cropping(to: crop) else { return false }
            let width = prose.width, height = prose.height
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
                guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                              bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(prose, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard rendered else { return false }
            edgeCount = 0
            for y in stride(from: 0, to: height, by: 2) {
                for x in stride(from: 1, to: width, by: 2) {
                    let index = (y * width + x) * 4
                    let red = abs(Int(pixels[index]) - Int(pixels[index - 4]))
                    let green = abs(Int(pixels[index + 1]) - Int(pixels[index - 3]))
                    let blue = abs(Int(pixels[index + 2]) - Int(pixels[index - 2]))
                    let contrast = max(red, max(green, blue))
                    if contrast > 40 { edgeCount += 1 }
                }
            }
            // Several visible lines yield thousands of edges. An empty pane,
            // insertion caret or a single gutter badge cannot satisfy this.
            return edgeCount > 150
        }, object: nil)
        let result: XCTWaiter.Result = XCTWaiter.wait(for: [expected], timeout: 10)
        if result != .completed {
            let screen = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screen.name = "Full screen at missing prose"
            screen.lifetime = .keepAlways
            add(screen)
        }
        if let lastScreenshot {
            let attachment = XCTAttachment(screenshot: lastScreenshot)
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertEqual(result, .completed, "Visible prose is missing (\(edgeCount) contrasting pixel edges)",
                       file: file, line: line)
    }

    private func waitForScrollPosition(
        in window: XCUIElement, matching predicate: @escaping (Double) -> Bool
    ) throws -> Double {
        // The document map is a sibling of the scroll view. Querying within
        // the scroll view observes AppKit's actual vertical viewport control.
        let scroller = window.scrollViews.firstMatch.scrollBars.firstMatch
        var position: Double?
        var lastValue = "No vertical scroller"
        let expected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard scroller.exists else { return false }
            let raw = scroller.value
            lastValue = String(describing: raw)
            guard let value = self.scrollFraction(raw), predicate(value) else { return false }
            position = value
            return true
        }, object: nil)
        let result = XCTWaiter.wait(for: [expected], timeout: 10)
        if result != .completed {
            let screen = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screen.name = "Full screen at unexpected scroll position"
            screen.lifetime = .keepAlways
            add(screen)
        }
        XCTAssertEqual(result, .completed,
                       "Expected native document scroll position. Last value: \(lastValue). \(window.debugDescription)")
        return try XCTUnwrap(position)
    }

    private func scrollFraction(_ value: Any?) -> Double? {
        let fraction: Double?
        if let number = value as? NSNumber {
            fraction = number.doubleValue
        } else if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            fraction = trimmed.hasSuffix("%")
                ? Double(trimmed.dropLast()).map { $0 / 100 }
                : Double(trimmed)
        } else { fraction = nil }
        guard let fraction, fraction.isFinite, (0...1).contains(fraction) else { return nil }
        return fraction
    }

    private func waitForFile(_ url: URL, timeout: TimeInterval) -> Bool {
        let created = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: url.path) },
            object: nil
        )
        return XCTWaiter.wait(for: [created], timeout: timeout) == .completed
    }

    private func waitForButton(
        in window: XCUIElement,
        titles: [String],
        timeout: TimeInterval
    ) -> XCUIElement? {
        let action = window.buttons.matching(NSPredicate(format: "label IN %@", titles)).firstMatch
        return action.waitForExistence(timeout: timeout) ? action : nil
    }
}
