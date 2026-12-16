import AppKit
import MarkdownCore

extension MarkdownTextView {
    /// NSTextView otherwise asks Launch Services to open its `.link` attribute
    /// during `super.mouseDown`, before our Markdown handler runs. Mouse
    /// tracking below owns that gesture (including drag selection); other
    /// native activations use the same host boundary as keyboard navigation.
    public override func clicked(onLink link: Any, at charIndex: Int) {
        guard !isTrackingMouseSelection, mode != .source else { return }
        let offset = currentDisplayMap.sourceOffset(forTextKit: charIndex)
        guard let hit = attribute(.drLink, atSourceOffset: offset),
              let destination = hit.value as? String else { return }
        markdownDelegate?.markdownTextView(
            self, didActivateLink: destination, at: hit.range,
            modifiers: NSApp.currentEvent?.modifierFlags ?? []
        )
    }

    public func activateLinkAtCaret() -> Bool {
        guard let hit = linkAtCaret() else { return false }
        markdownDelegate?.markdownTextView(
            self,
            didActivateLink: hit.destination,
            at: hit.range,
            modifiers: []
        )
        return true
    }

    public func moveToLink(forward: Bool) -> Bool {
        guard let storage = textStorage, storage.length > 0 else { return false }
        var links: [NSRange] = []
        storage.enumerateAttribute(
            .drLink,
            in: NSRange(location: 0, length: storage.length)
        ) { value, range, _ in
            if value is String { links.append(range) }
        }
        guard !links.isEmpty else { return false }
        let caret = sourceSelectedRange.location
        let target: NSRange
        if forward {
            target = links.first { $0.location > caret } ?? links[0]
        } else {
            target = links.last { $0.location < caret } ?? links[links.count - 1]
        }
        setSourceSelectedRanges([NSRange(location: target.location, length: 0)])
        scroll(toOffset: target.location, position: .visible, animated: true)
        return true
    }

    private func linkAtCaret() -> (destination: String, range: NSRange)? {
        guard let storage = textStorage, storage.length > 0 else { return nil }
        let caret = min(sourceSelectedRange.location, storage.length - 1)
        for offset in [caret, max(0, caret - 1)] {
            var range = NSRange()
            if let destination = storage.attribute(
                .drLink,
                at: offset,
                longestEffectiveRange: &range,
                in: NSRange(location: 0, length: storage.length)
            ) as? String {
                return (destination, range)
            }
        }
        return nil
    }

    private struct CheckboxHit {
        var markOffset: Int
        var checked: Bool
        var blockRange: NSRange
    }

    public func sourceOffset(at point: NSPoint) -> Int {
        currentDisplayMap.sourceOffset(forTextKit: characterIndexForInsertion(at: point))
    }

    func attribute(_ key: NSAttributedString.Key, at point: NSPoint) -> (value: Any, range: NSRange)? {
        attribute(key, at: point, sourceOffset: sourceOffset(at: point))
    }

    /// Attribute under a point when the caller already resolved its source
    /// offset. Inline targets need one extra check: TextKit returns the nearest
    /// insertion boundary, so the usual `offset - 1` fallback can otherwise
    /// make the whitespace immediately after a link activate that link.
    private func attribute(
        _ key: NSAttributedString.Key,
        at point: NSPoint,
        sourceOffset offset: Int
    ) -> (value: Any, range: NSRange)? {
        let pointSensitive = key == .drLink || key == .drPathToken || key == .drReference
        guard let storage = textStorage, storage.length > 0 else { return nil }
        for candidate in [offset, offset - 1]
            where candidate >= 0 && candidate < storage.length {
            guard let hit = attributeValue(key, atSourceOffset: candidate) else { continue }
            if pointSensitive, !renderedTextContains(point, sourceRange: hit.range) { continue }
            return hit
        }
        return nil
    }

    func attribute(
        _ key: NSAttributedString.Key,
        atSourceOffset offset: Int
    ) -> (value: Any, range: NSRange)? {
        guard let storage = textStorage, storage.length > 0 else { return nil }
        for candidate in [offset, offset - 1] where candidate >= 0 && candidate < storage.length {
            if let hit = attributeValue(key, atSourceOffset: candidate) { return hit }
        }
        return nil
    }

    private func attributeValue(
        _ key: NSAttributedString.Key,
        atSourceOffset offset: Int
    ) -> (value: Any, range: NSRange)? {
        guard let storage = textStorage, storage.length > 0,
              offset >= 0, offset < storage.length else { return nil }
        var range = NSRange(location: 0, length: 0)
        guard let value = storage.attribute(key, at: offset, effectiveRange: &range) else { return nil }
        return (value, range)
    }

    func fragmentPayload(at point: NSPoint) -> (payload: FragmentPayload, range: NSRange)? {
        fragmentPayload(atSourceOffset: sourceOffset(at: point))
    }

    func fragmentPayload(atSourceOffset offset: Int) -> (payload: FragmentPayload, range: NSRange)? {
        let hit = attribute(.drFragment, atSourceOffset: offset)
        let direct = hit?.value as? FragmentPayload
        if let hit, let payload = direct,
           payload.kind != .callout, payload.kind != .listOrnament {
            return (payload, hit.range)
        }
        guard let storage = textStorage, offset >= 0, offset < storage.length else { return nil }
        let paragraph = (storage.string as NSString).paragraphRange(for: NSRange(location: offset, length: 0))
        if let payload = FragmentProvider.payload(in: storage, paragraph: paragraph),
           payload.kind == .listOrnament, payload.sourceRange.contains(offset: offset) {
            let isInnermost = direct.map {
                payload.sourceRange.location >= $0.sourceRange.location
                    && payload.sourceRange.upperBound <= $0.sourceRange.upperBound
            } ?? true
            if isInnermost { return (payload, payload.sourceRange) }
        }
        if let hit, let direct { return (direct, hit.range) }
        return nil
    }

    public override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    public override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        // Keep the chip alive while the pointer crosses into the adjacent
        // gutter.  AppKit sends `mouseExited` before the rail's tracking area
        // receives `mouseEntered`; clearing here made the control disappear
        // for one frame and discarded the heading target mid-handoff.
        if let rail = gutterRail,
           rail.window === window,
           rail.bounds.contains(rail.convert(event.locationInWindow, from: nil)) {
            return
        }
        clearHoverState()
    }

    func updateHover(at point: NSPoint) {
        var needsRedraw = false
        let offset = sourceOffset(at: point)
        let payload = fragmentPayload(atSourceOffset: offset)?.payload
        let linkHit = attribute(.drLink, at: point, sourceOffset: offset)

        let code = codeFragment(at: point, sourceOffset: offset)?.payload.sourceRange
        let hoveredFragment = code ?? (payload?.kind == .image || payload?.kind == .frontMatter ? payload?.sourceRange : nil)
        if fragmentContext.hoveredFragmentRange != hoveredFragment {
            fragmentContext.hoveredFragmentRange = hoveredFragment
            foregroundInvalidationHandler?(nil)
            needsRedraw = true
        }

        var rowRange: NSRange?
        if payload?.kind == .table, let table = payload?.tableData {
            rowRange = table.rows.first { !$0.isHeader && $0.range.contains(offset: offset) }?.range
        }
        if fragmentContext.hoveredTableRow != rowRange {
            fragmentContext.hoveredTableRow = rowRange
            needsRedraw = true
        }

        let headingIndex = parsedDocument.headings.firstIndex { $0.range.contains(offset: offset) }
        if hoveredHeadingIndex != headingIndex {
            hoveredHeadingIndex = headingIndex
            gutterRail?.needsDisplay = true
        }

        // The cursor is owned by `cursorUpdate`, which is AppKit's sanctioned
        // path and cooperates with the text view's own i-beam cursor rect.
        // Setting it from a mouse-moved handler as well made it flicker.

        var linkRange: NSRange?
        if let linkHit, linkHit.range.length > 0, payload?.kind != .image {
            linkRange = linkHit.range
        } else if let pathHit = attribute(.drPathToken, at: point, sourceOffset: offset),
                  pathHit.range.length > 0,
                  attribute(.drPathExists, atSourceOffset: offset)?.value as? Bool == true {
            linkRange = pathHit.range
        }
        if linkRange != hoveredLinkRange {
            hoveredLinkRange = linkRange
            needsDisplay = true
        }

        let nextToolTip: String?
        if payload?.kind == .image {
            let alt = payload?.detail.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            nextToolTip = alt.isEmpty ? nil : alt
        } else if payload?.kind == .frontMatter, canEditFrontMatter {
            nextToolTip = "Edit front matter"
        } else if let hit = attribute(.drReference, at: point, sourceOffset: offset),
                  let identifier = hit.value as? String,
                  let footnote = parsedDocument.footnotes[identifier] {
            nextToolTip = parsedDocument.substring(footnote.contentRange)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let destination = linkHit?.value as? String {
            nextToolTip = destination
        } else {
            nextToolTip = nil
        }
        if toolTip != nextToolTip { toolTip = nextToolTip }

        if needsRedraw { needsDisplay = true }
    }

    func clearHoverState() {
        fragmentContext.hoveredFragmentRange = nil
        foregroundInvalidationHandler?(nil)
        fragmentContext.hoveredTableRow = nil
        hoveredHeadingIndex = nil
        hoveredLinkRange = nil
        toolTip = nil
        needsDisplay = true
        gutterRail?.needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    private func hasInteractiveTarget(at point: NSPoint) -> Bool {
        if semanticCheckbox(at: point) != nil { return true }
        let offset = sourceOffset(at: point)
        if let code = codeFragment(at: point, sourceOffset: offset),
           code.role == .collapsedChip || copyControlContains(point, in: code) { return true }
        if mode == .live {
            return attribute(.drCheckbox, at: point, sourceOffset: offset) != nil
                || attribute(.drLink, at: point, sourceOffset: offset) != nil
                || attribute(.drReference, at: point, sourceOffset: offset) != nil
                || attribute(.drPathToken, at: point, sourceOffset: offset) != nil
                || fragmentPayload(atSourceOffset: offset)?.payload.kind == .image
                || (canEditFrontMatter && fragmentPayload(atSourceOffset: offset)?.payload.kind == .frontMatter)
        }
        guard mode == .read else { return false }
        return attribute(.drLink, at: point, sourceOffset: offset) != nil
            || attribute(.drReference, at: point, sourceOffset: offset) != nil
            || attribute(.drPathToken, at: point, sourceOffset: offset) != nil
            || fragmentPayload(atSourceOffset: offset)?.payload.kind == .image
            || (canEditFrontMatter && fragmentPayload(atSourceOffset: offset)?.payload.kind == .frontMatter)
    }

    private func setPointerCursor(interactive: Bool) {
        if interactive {
            NSCursor.pointingHand.set()
        } else if isEditable {
            NSCursor.iBeam.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    private func confirmCheckboxToggle(in blockRange: NSRange, checked: Bool) {
        guard !styleSheet.reduceMotion else {
            setNeedsDisplay(pulseInvalidationRect(for: [blockRange]))
            return
        }
        fragmentContext.beginCheckboxPulse(blockRange, checked: checked)
        driveCheckboxPulseRedraw()
    }

    private func driveCheckboxPulseRedraw() {
        armMotionDriver()
    }

    func pulseInvalidationRect(for ranges: [NSRange]) -> NSRect {
        var union = NSRect.zero
        for range in ranges {
            guard let start = rect(forOffset: range.location) else { continue }
            let end = rect(forOffset: max(range.location, range.upperBound - 1)) ?? start
            union = union.isEmpty ? start.union(end) : union.union(start.union(end))
        }
        guard !union.isEmpty else { return bounds }
        union.origin.x = bounds.minX
        union.size.width = bounds.width
        return union.insetBy(dx: 0, dy: -RenderMetrics.verticalInset)
    }

    public override func cursorUpdate(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        setPointerCursor(interactive: hasInteractiveTarget(at: point))
    }

    private func clickActivates(
        _: NSRange,
        modifiers: NSEvent.ModifierFlags,
        clickCount: Int
    ) -> Bool {
        guard mode != .source else { return false }
        guard clickCount == 1 else { return false }
        let editingModifiers: NSEvent.ModifierFlags = [.option, .shift, .control]
        return mode == .read || modifiers.intersection(editingModifiers).isEmpty
    }

    public override func mouseDown(with event: NSEvent) {
        interruptAnimatedScroll()
        let continuesTextSelection = restoreMouseSelectionPresentation(for: event)
        let point = convert(event.locationInWindow, from: nil)
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let selectionModifiers: NSEvent.ModifierFlags = [.command, .option, .shift, .control]
        let mathSelection = modifiers.intersection(selectionModifiers).isEmpty
            ? renderedMathSelection(at: point, clickCount: event.clickCount) : nil
        if continuesTextSelection {
            let trackingEvent = attribute(.drLink, at: point) == nil ? event : linkSelectionEvent(event, modifiers: modifiers)
            trackTextMouseSelection(with: trackingEvent, mathSelection: mathSelection)
            return
        }
        var activateAfterTracking: (() -> Void)?
        var activatedImage: NSRange?

        if sourceFocusDoneRect?.insetBy(dx: -4, dy: -4).contains(point) == true {
            clearSourceFocus()
            return
        }

        if handleCodeBlockChrome(at: point) { return }

        if mode != .source, canEditFrontMatter,
           let hit = fragmentPayload(at: point),
           hit.payload.kind == .frontMatter,
           clickActivates(
               hit.payload.sourceRange,
               modifiers: modifiers,
               clickCount: event.clickCount
           ) {
            markdownDelegate?.markdownTextView(
                self,
                didActivateFrontMatterAt: hit.payload.sourceRange
            )
            return
        }

        if mode != .source, let hit = attribute(.drElided, at: point) {
            expandElision(at: hit.range.location)
            return
        }

        if let hit = semanticCheckbox(at: point) {
            guard event.clickCount == 1 else { return }
            markdownDelegate?.markdownTextView(self, didToggleCheckboxAtMarkOffset: hit.markOffset)
            confirmCheckboxToggle(in: hit.blockRange, checked: !hit.checked)
            return
        }

        if mode != .source, let hit = attribute(.drCheckbox, at: point) {
            guard event.clickCount == 1 else { return }
            let wasChecked = (hit.value as? Bool) ?? false
            markdownDelegate?.markdownTextView(self, didToggleCheckboxAtMarkOffset: hit.range.location)
            if let blockRange = fragmentPayload(at: point)?.payload.sourceRange {
                confirmCheckboxToggle(in: blockRange, checked: !wasChecked)
            }
            return
        }

        if let hit = attribute(.drPathToken, at: point), let token = hit.value as? PathToken,
           clickActivates(hit.range, modifiers: modifiers, clickCount: event.clickCount) {
            activateAfterTracking = { [weak self] in
                guard let self else { return }
                self.markdownDelegate?.markdownTextView(
                    self, didActivatePathToken: token, at: hit.range
                )
            }
        }
        let link = attribute(.drLink, at: point)
        if let hit = link, let destination = hit.value as? String,
           clickActivates(hit.range, modifiers: modifiers, clickCount: event.clickCount) {
            activateAfterTracking = { [weak self] in
                guard let self else { return }
                self.markdownDelegate?.markdownTextView(
                    self,
                    didActivateLink: destination,
                    at: hit.range,
                    modifiers: modifiers
                )
            }
        }
        if let hit = attribute(.drReference, at: point),
           let identifier = hit.value as? String,
           let footnote = parsedDocument.footnotes[identifier],
           clickActivates(hit.range, modifiers: modifiers, clickCount: event.clickCount) {
            activateAfterTracking = { [weak self] in
                guard let self else { return }
                self.markdownDelegate?.markdownTextView(self, didNavigateTo: footnote.range.location)
                self.scroll(toOffset: footnote.range.location, position: .visible, animated: true)
            }
        }
        if let payload = fragmentPayload(at: point)?.payload, payload.kind == .image,
           clickActivates(
               payload.sourceRange,
               modifiers: modifiers,
               clickCount: event.clickCount
           ) {
            if !fragmentContext.revealsObject(.image, at: payload.sourceRange),
               !fragmentContext.isSourceFocused(payload.sourceRange) {
                activatedImage = payload.sourceRange
            }
            activateAfterTracking = { [weak self] in
                guard let self else { return }
                self.markdownDelegate?.markdownTextView(
                    self,
                    didActivateImage: payload.detail,
                    at: payload.sourceRange
                )
            }
        }

        if event.clickCount == 1, modifiers.isEmpty,
           let redirect = redirectedCodeFenceCaret(at: point) {
            window?.makeFirstResponder(self)
            setSourceSelectedRanges([NSRange(location: redirect, length: 0)])
            handleSelectionChanged(allowTypewriterScrolling: false)
            return
        }

        if activateAfterTracking == nil {
            rememberMouseSelectionPresentation(for: event, at: point)
        }
        let trackingEvent = link == nil ? event : linkSelectionEvent(event, modifiers: modifiers)
        trackTextMouseSelection(
            with: trackingEvent, mathSelection: mathSelection,
            activatedImage: activatedImage, activateAfterTracking: activateAfterTracking)
    }

    private func trackTextMouseSelection(
        with event: NSEvent, mathSelection: NSRange?, activatedImage: NSRange? = nil,
        activateAfterTracking: (() -> Void)? = nil
    ) {
        // `super` owns the whole click/drag gesture.  Make the target first
        // responder explicitly; relying on the window's default mouse routing
        // leaves a split-pane click visually correct but sends the next key to
        // the other pane on some AppKit layouts.  Delay marker reveal until
        // it resolves to a caret or a selection, so selection never causes a
        // transient source flash or moves the glyphs under the pointer.
        window?.makeFirstResponder(self)
        isTrackingMouseSelection = true
        suppressesCaretReveal = true
        super.mouseDown(with: event)
        isTrackingMouseSelection = false
        suppressesCaretReveal = false

        // The formula is drawn in the center of the fragment. TextKit's
        // invisible source glyphs sit at the left and a centered click can
        // resolve outside the block. Align a caret or multi-click selection
        // to the formula source after AppKit finishes tracking the gesture.
        if let mathSelection, event.clickCount > 1 || sourceSelectedRange.length == 0 {
            setSourceSelectedRanges([mathSelection])
        }

        if mode == .live, let activatedImage, sourceSelectedRange.length == 0,
           sourceSelectedRange.location > activatedImage.location,
           sourceSelectedRange.location < activatedImage.upperBound {
            setSourceSelectedRanges([NSRange(location: activatedImage.location, length: 0)],
                                    preservingEditCaret: true)
        }

        if case .scoped(let focus) = sourceFocus {
            let selection = sourceSelectedRange
            let remainsInside = selection.length == 0
                ? focus.contains(offset: selection.location)
                : NSIntersectionRange(focus, selection).length > 0
            if !remainsInside {
                clearSourceFocus()
                return
            }
        }
        handleSelectionChanged(allowTypewriterScrolling: false)
        if sourceSelectedRange.length == 0 {
            activateAfterTracking?()
        }
    }

    private func linkSelectionEvent(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) -> NSEvent {
        // Live mode uses Option to select link text without following it.
        // AppKit's Option-modified tracking can narrow a word to one character
        // at mouse-up. Hand it the normal multi-click selection gesture.
        guard mode == .live, event.clickCount > 1,
              modifiers.intersection([.option, .shift, .control, .command]) == .option else { return event }
        return NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: event.locationInWindow,
            modifierFlags: event.modifierFlags.subtracting(.option),
            timestamp: event.timestamp,
            windowNumber: event.windowNumber,
            context: nil,
            eventNumber: event.eventNumber,
            clickCount: event.clickCount,
            pressure: event.pressure
        ) ?? event
    }

    private func semanticCheckbox(at point: NSPoint) -> CheckboxHit? {
        guard mode != .source else { return nil }
        let columnLeft = textContainerOrigin.x
        let sampleX = min(max(point.x, columnLeft + 1), columnLeft + styleSheet.measureWidth - 1)
        let pointOffset = sourceOffset(at: NSPoint(x: sampleX, y: point.y))
        let bodySize = styleSheet.bodyFont().pointSize
        for task in parsedDocument.tasks {
            if let focus = sourceFocus.range,
               focus.contains(offset: task.markRange.location) {
                continue
            }
            guard task.contentRange.contains(offset: pointOffset)
                || task.markRange.contains(offset: pointOffset) else { continue }
            guard let textRect = rect(forOffset: task.contentRange.location) else { continue }
            let centreY = textRect.minY + min(styleSheet.lineHeight, textRect.height) * 0.44
            let target = ListOrnamentFragment.taskHitRect(
                textEdge: textRect.minX,
                centreY: centreY,
                bodySize: bodySize
            )
            guard target.contains(point) else { continue }
            let block = parsedDocument.root.block(at: task.markRange.location)
            return CheckboxHit(
                markOffset: task.markRange.location,
                checked: task.isChecked,
                blockRange: block?.range ?? task.contentRange
            )
        }
        return nil
    }

    public override func cancelOperation(_ sender: Any?) {
        guard sourceFocus != .none else {
            super.cancelOperation(sender)
            return
        }
        clearSourceFocus()
    }

    func redirectedCodeFenceCaret(at point: NSPoint) -> Int? {
        guard mode != .source, let storage = textStorage, storage.length > 0 else { return nil }
        let offset = sourceOffset(at: point)
        guard let payload = fragmentPayload(atSourceOffset: offset)?.payload,
              payload.kind == .codeBlock, let body = payload.codeContentRange,
              body.length > 0, body.upperBound <= storage.length else { return nil }
        let block = payload.sourceRange
        if let focus = sourceFocus.range, NSIntersectionRange(focus, block).length > 0 { return nil }

        if body.location > block.location, offset < body.location {
            return body.location
        }
        if body.upperBound < block.upperBound, offset >= body.upperBound {
            let text = storage.string as NSString
            let lastLine = text.lineRange(for: NSRange(location: body.upperBound - 1, length: 0))
            return max(body.location, RangeSet.contentEnd(ofParagraph: lastLine, text: text))
        }
        return nil
    }

    func handleCodeBlockChrome(at point: NSPoint, pasteboard: NSPasteboard = .general) -> Bool {
        guard let code = codeFragment(at: point, sourceOffset: sourceOffset(at: point)) else { return false }
        if code.role == .collapsedChip {
            setCodeBlockCollapsed(false, at: code.payload.sourceRange.location)
            return true
        }
        guard copyControlContains(point, in: code) else { return false }
        return copyCodeBlock(code.payload, pasteboard: pasteboard)
    }

    private func copyControlContains(_ point: CGPoint, in code: CodeBlockFragment) -> Bool {
        let origin = textContainerOrigin
        let local = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
        return code.copyButtonInTextContainer?.contains(local) == true
    }

    private func codeFragment(at point: CGPoint, sourceOffset: Int) -> CodeBlockFragment? {
        guard mode != .source, let layout = textLayoutManager else { return nil }
        let origin = textContainerOrigin
        let local = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
        guard local.x >= 0, local.x <= columnWidth else { return nil }
        if let code = layout.textLayoutFragment(for: local) as? CodeBlockFragment,
           code.bandInTextContainer.contains(local) { return code }

        guard let hit = fragmentPayload(atSourceOffset: sourceOffset)?.payload,
              hit.kind == .codeBlock || hit.kind == .collapsedCodeBlock else { return nil }
        for candidate in [sourceOffset, sourceOffset - 1] where candidate >= 0 {
            let offset = currentDisplayMap.textKitOffset(forSource: candidate)
            guard let location = layout.location(layout.documentRange.location, offsetBy: offset),
                  let code = layout.textLayoutFragment(for: location) as? CodeBlockFragment,
                  code.bandInTextContainer.contains(local) else { continue }
            return code
        }
        return nil
    }

    func drawHoveredCodeControls(in rect: CGRect) {
        guard mode != .source, let range = fragmentContext.hoveredFragmentRange,
              let layout = textLayoutManager,
              let viewport = layout.textViewportLayoutController.viewportRange,
              let context = NSGraphicsContext.current?.cgContext else { return }
        let first = range.location
        let last = max(first, range.upperBound - 1)
        let origin = textContainerOrigin
        for offset in [first, last] {
            let textKit = currentDisplayMap.textKitOffset(forSource: offset)
            guard let location = layout.location(layout.documentRange.location, offsetBy: textKit),
                  viewport.contains(location),
                  let code = layout.textLayoutFragment(for: location) as? CodeBlockFragment,
                  code.payload.sourceRange == range else { continue }
            if offset == last && offset != first && code.role != .closeChrome { continue }
            code.drawCopyControl(at: origin, in: rect, context: context)
            if first == last { break }
        }
    }

    func copyCodeBlockForAccessibility(pasteboard: NSPasteboard = .general) -> Bool {
        let payload: FragmentPayload?
        if let range = fragmentContext.hoveredFragmentRange,
           let storage = textStorage, range.location >= 0, range.location < storage.length,
           let value = storage.attribute(.drFragment, at: range.location, effectiveRange: nil) {
            payload = value as? FragmentPayload
        } else {
            let selection = sourceSelectedRange
            guard let storage = textStorage, selection.location >= 0, selection.location < storage.length else {
                return false
            }
            payload = storage.attribute(.drFragment, at: selection.location, effectiveRange: nil) as? FragmentPayload
        }
        guard let payload,
              payload.kind == .codeBlock || payload.kind == .collapsedCodeBlock else { return false }
        return copyCodeBlock(payload, pasteboard: pasteboard)
    }

    private func copyCodeBlock(_ payload: FragmentPayload, pasteboard: NSPasteboard = .general) -> Bool {
        let code = codeText(of: payload)
        guard !code.isEmpty else { return false }
        pasteboard.clearContents()
        pasteboard.setString(code, forType: .string)
        fragmentContext.copiedCodeRange = payload.sourceRange
        copiedCodeFeedbackWorkItem?.cancel()
        foregroundInvalidationHandler?(nil)
        let copiedRange = payload.sourceRange
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.fragmentContext.copiedCodeRange == copiedRange else { return }
            self.fragmentContext.copiedCodeRange = nil
            self.foregroundInvalidationHandler?(nil)
        }
        copiedCodeFeedbackWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: work)
        return true
    }

    private func codeText(of payload: FragmentPayload) -> String {
        guard let storage = textStorage, let body = payload.codeContentRange else { return "" }
        let range = NSIntersectionRange(body, NSRange(location: 0, length: storage.length))
        guard range.length > 0 else { return "" }
        let text = storage.string as NSString
        var end = range.upperBound
        if end < payload.sourceRange.upperBound {
            if text.character(at: end - 1) == 0x0A { end -= 1 }
            if end > range.location, text.character(at: end - 1) == 0x0D { end -= 1 }
        }
        return text.substring(with: NSRange(location: range.location, length: end - range.location))
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let offset = sourceOffset(at: point)
        let target = contextTarget(at: point, offset: offset)
        if let menu = markdownDelegate?.markdownTextView(self, wantsContextMenuFor: target) { return menu }
        return super.menu(for: event)
    }

    private func contextTarget(at point: NSPoint, offset: Int) -> ContextTarget {
        if let hit = attribute(.drPathToken, at: point, sourceOffset: offset), let token = hit.value as? PathToken {
            return ContextTarget(kind: .pathToken(token), sourceRange: hit.range, hitOffset: offset)
        }
        if let hit = fragmentPayload(at: point) {
            switch hit.payload.kind {
            case .codeBlock, .collapsedCodeBlock:
                return ContextTarget(
                    kind: .codeBlock(hit.payload.sourceRange),
                    sourceRange: hit.payload.sourceRange,
                    hitOffset: offset
                )
            case .table:
                return ContextTarget(
                    kind: .table(hit.payload.sourceRange),
                    sourceRange: hit.payload.sourceRange,
                    hitOffset: offset
                )
            case .image:
                return ContextTarget(
                    kind: .image(hit.payload.detail),
                    sourceRange: hit.payload.sourceRange,
                    hitOffset: offset
                )
            default:
                break
            }
        }
        if let hit = attribute(.drLink, at: point, sourceOffset: offset), let destination = hit.value as? String {
            return ContextTarget(kind: .link(destination), sourceRange: hit.range, hitOffset: offset)
        }
        if let index = parsedDocument.headings.firstIndex(where: { $0.range.contains(offset: offset) }) {
            return ContextTarget(
                kind: .heading(index),
                sourceRange: parsedDocument.headings[index].sectionRange,
                hitOffset: offset
            )
        }
        let selection = sourceSelectedRange
        if selection.length > 0, selection.contains(offset: offset) {
            return ContextTarget(kind: .selection, sourceRange: selection, hitOffset: offset)
        }
        return ContextTarget(
            kind: .plain,
            sourceRange: NSRange(location: offset, length: 0),
            hitOffset: offset
        )
    }

    @discardableResult
    public func performSourceEdit(
        range: NSRange,
        replacement: String,
        provenance: String = "Edit"
    ) -> Bool {
        guard isEditable, let storage = textStorage else { return false }
        let clamped = NSRange(location: max(0, min(range.location, storage.length)),
                              length: max(0, min(range.length, storage.length - min(range.location, storage.length))))
        // Capture before `didChangeText()` can run AppKit's implicit
        // make-caret-visible path. Capturing after the mutation records the
        // teleported camera as if it were intentional.
        let viewportAnchor = captureViewportAnchor()
        // AppKit's `shouldChangeText` coalesces into the undo manager. Synthetic
        // key events (and a few edge focus paths) can arrive with no open group;
        // open one so typing never traps on `NSUndoManager` state.
        let undo = undoManager
        let openedUndoGroup = undo.map { $0.groupingLevel == 0 } ?? false
        if openedUndoGroup { undo?.beginUndoGrouping() }
        defer { if openedUndoGroup { undo?.endUndoGrouping() } }
        guard shouldChangeText(in: clamped, replacementString: replacement) else { return false }
        if zoomLevel != .everything { zoomLevel = .everything }

        let oldParagraphs = paragraphIndex
        let oldHiddenRanges = currentDisplayMap.baseHiddenRangesForEditProjection
        let deletedText = storage.attributedSubstring(from: clamped).string
        let inserted = (replacement as NSString).length
        let projectedViewportAnchor = projectViewportAnchor(
            viewportAnchor, across: clamped, insertedLength: inserted
        )
        let preservesParagraphStructure = !containsParagraphSeparator(deletedText)
            && !containsParagraphSeparator(replacement)
        projectFragmentPayloads(across: clamped, insertedLength: inserted)
        lastMutationProvenance = provenance
        beginSourceEdit()
        storage.replaceCharacters(in: clamped, with: replacement)
        rebuildParagraphIndex()
        adjustScopedSourceFocus(forEdit: clamped, insertedLength: inserted)
        projectDisplayMapAcrossEdit(
            clamped,
            insertedLength: inserted,
            oldParagraphs: oldParagraphs,
            oldHiddenRanges: oldHiddenRanges,
            preservesParagraphStructure: preservesParagraphStructure
        )
        didChangeText()
        endSourceEdit()

        markdownDelegate?.markdownTextView(self, didEdit: clamped, delta: inserted - clamped.length)
        shouldFollowCaretAfterLocalEdit = true
        localEditViewportAnchor = projectedViewportAnchor
        setSourceSelectedRanges([NSRange(location: clamped.location + inserted, length: 0)], preservingEditCaret: true)
        handleSelectionChanged(preservingViewport: projectedViewportAnchor)
        return true
    }

    private func projectFragmentPayloads(across range: NSRange, insertedLength: Int) {
        guard let storage = textStorage, storage.length > 0 else { return }
        var seen = Set<ObjectIdentifier>()
        let start = paragraphIndex.paragraphRange(containing: min(range.location, storage.length)).location
        storage.enumerateAttribute(
            .drFragment,
            in: NSRange(location: start, length: storage.length - start)
        ) { value, _, _ in
            guard let payload = value as? FragmentPayload else { return }
            let identity = ObjectIdentifier(payload)
            guard seen.insert(identity).inserted else { return }
            payload.projectSourceRanges(across: range, insertedLength: insertedLength)
        }
    }

    private func containsParagraphSeparator(_ string: String) -> Bool {
        string.unicodeScalars.contains {
            switch $0.value {
            case 0x0A, 0x0D, 0x0085, 0x2028, 0x2029:
                return true
            default:
                return false
            }
        }
    }

    private func adjustScopedSourceFocus(forEdit edit: NSRange, insertedLength: Int) {
        guard case .scoped(let focus) = sourceFocus else { return }
        let delta = insertedLength - edit.length
        let storageLength = textStorage?.length ?? 0
        let start: Int
        if edit.location < focus.location, edit.upperBound <= focus.location {
            start = focus.location + delta
        } else if edit.location < focus.location {
            start = edit.location
        } else {
            start = focus.location
        }

        let end: Int
        let insertsAtFocusedEOF = edit.length == 0 && edit.location == focus.upperBound
            && edit.location == storageLength - delta
        if edit.location >= focus.upperBound, !insertsAtFocusedEOF {
            end = focus.upperBound
        } else if edit.upperBound <= focus.upperBound {
            end = focus.upperBound + delta
        } else {
            end = edit.location + insertedLength
        }

        let lower = max(0, min(start, storageLength))
        let upper = max(lower, min(end, storageLength))
        let first = paragraphIndex.paragraphRange(containing: lower)
        let lastOffset = max(lower, upper - 1)
        let last = paragraphIndex.paragraphRange(containing: lastOffset)
        let adjusted = first.union(last)
        sourceFocus = .scoped(adjusted)
        fragmentContext.sourceFocusRange = adjusted
    }

    var hasActiveComposition: Bool { composingParagraph != nil || hasMarkedText() }

    /// An input method edits the storage itself, so `performSourceEdit` never
    /// sees the change. Give it the same bookkeeping here. Without it, the
    /// paragraphs below keep the layout they had before the edit and draw over
    /// the text that moved, and every marker in view shows until the next parse.
    private func performInputMethodEdit(_ edit: () -> Void) {
        let oldParagraphs = paragraphIndex
        let oldHiddenRanges = currentDisplayMap.baseHiddenRangesForEditProjection
        let anchor = captureViewportAnchor()
        isPerformingInputMethodEdit = true
        // Downright manages undo groups itself. AppKit's input manager still
        // expects one around native edits performed during composition.
        let undo = undoManager
        let opened = undo?.groupingLevel == 0
        if opened { undo?.beginUndoGrouping() }
        edit()
        if opened { undo?.endUndoGrouping() }
        isPerformingInputMethodEdit = false
        guard let storage = textStorage, let extent = inputMethodEdit else { return }
        inputMethodEdit = nil
        compositionEdit = compositionEdit?.followed(by: extent) ?? extent
        // The projected map hides the composing paragraph's markers again, so
        // it would move a caret beside one out of the candidate.
        let selection = sourceSelectedRanges
        let replaced = extent.replaced(in: storage.length)
        let inserted = extent.inserted(in: storage.length)
        projectFragmentPayloads(across: replaced, insertedLength: inserted.length)
        rebuildParagraphIndex()
        adjustScopedSourceFocus(forEdit: replaced, insertedLength: inserted.length)
        projectDisplayMapAcrossEdit(
            replaced, insertedLength: inserted.length,
            oldParagraphs: oldParagraphs, oldHiddenRanges: oldHiddenRanges,
            preservesParagraphStructure: oldParagraphs.starts.count == paragraphIndex.starts.count
                && !containsParagraphSeparator(storage.attributedSubstring(from: inserted).string)
        )
        if composingParagraph != nil {
            composingParagraph = paragraphRange(containing: inserted.location)
        }
        refreshDisplayMapForComposition(selection: selection)
        restoreViewport(to: projectViewportAnchor(anchor, across: replaced, insertedLength: inserted.length))
        scroll(toOffset: sourceSelectedRange.upperBound, position: .visible, animated: false)
        localEditViewportAnchor = captureViewportAnchor()
    }

    public override func insertText(_ string: Any, replacementRange: NSRange) {
        guard isEditable else { return }
        if hasActiveComposition {
            performInputMethodEdit { super.insertText(string, replacementRange: replacementRange) }
            finishCompositionIfNeeded()
            return
        }
        let text = (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
        let target = replacementRange.location == NSNotFound
            ? sourceSelectedRange
            : currentDisplayMap.sourceRange(forTextKit: replacementRange)
        performSourceEdit(range: target, replacement: text)
    }

    /// Select All is a source operation even in rendered Document mode. The
    /// display map intentionally omits Markdown markers, so AppKit's default
    /// implementation can select only the visible title/body and leave `##`,
    /// emphasis delimiters, task markers, or link syntax outside the range.
    public override func selectAll(_ sender: Any?) {
        guard isEditable, let storage = textStorage else {
            super.selectAll(sender)
            return
        }
        setSourceSelectedRanges([
            NSRange(location: 0, length: storage.length)
        ])
        handleSelectionChanged(allowTypewriterScrolling: false)
    }

    /// While an input method is composing, marker hiding is suspended in the
    /// composing paragraph so the hybrid and source spaces coincide there and
    /// AppKit's marked-text bookkeeping is exactly right.  A brief reflow at
    /// the start of composition is a fair price for correct CJK input.
    public override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        var replacement = replacementRange
        if composingParagraph == nil {
            let source = replacementRange.location == NSNotFound
                ? sourceSelectedRange : currentSelectionMap.sourceRange(forTextKit: replacementRange)
            composingParagraph = paragraphRange(containing: source.location)
            interruptAnimatedScroll()
            refreshDisplayMapForComposition()
            if replacementRange.location != NSNotFound {
                replacement = currentSelectionMap.textKitRange(forSource: source)
            }
        }
        performInputMethodEdit {
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacement)
        }
        finishCompositionIfNeeded()
    }

    public override func unmarkText() {
        super.unmarkText()
        finishCompositionIfNeeded()
    }

    private func finishCompositionIfNeeded() {
        guard composingParagraph != nil, !hasMarkedText() else { return }
        composingParagraph = nil
        refreshDisplayMapForComposition()
        // Candidates come and go. Report what the composition changed once it
        // ends, so a cancelled one leaves the change marks alone.
        if let extent = compositionEdit, let length = textStorage?.length {
            let replaced = extent.replaced(in: length)
            let inserted = extent.inserted(in: length).length
            if replaced.length > 0 || inserted > 0 {
                lastMutationProvenance = "Edit"
                markdownDelegate?.markdownTextView(self, didEdit: replaced, delta: inserted - replaced.length)
            }
        }
        compositionEdit = nil
        markdownDelegate?.markdownTextViewDidChangeSelection(self)
        markdownDelegate?.markdownTextViewDidFinishComposition(self)
    }

    public override func deleteBackward(_ sender: Any?) {
        guard isEditable else { return }
        if hasActiveComposition { performInputMethodEdit { super.deleteBackward(sender) }; return }
        let selection = sourceSelectedRange
        if selection.length > 0 { performSourceEdit(range: selection, replacement: ""); return }
        guard selection.location > 0, let storage = textStorage else { return }
        performSourceEdit(range: deletionRange(before: selection.location, in: storage), replacement: "")
    }

    public override func deleteForward(_ sender: Any?) {
        guard isEditable else { return }
        if hasActiveComposition { performInputMethodEdit { super.deleteForward(sender) }; return }
        let selection = sourceSelectedRange
        if selection.length > 0 { performSourceEdit(range: selection, replacement: ""); return }
        guard let storage = textStorage, selection.location < storage.length else { return }
        performSourceEdit(range: deletionRange(after: selection.location, in: storage), replacement: "")
    }

    public override func deleteBackwardByDecomposingPreviousCharacter(_ sender: Any?) {
        deleteBackward(sender)
    }

    public override func deleteWordBackward(_ sender: Any?) {
        guard isEditable else { return }
        if hasActiveComposition {
            performInputMethodEdit { super.deleteWordBackward(sender) }
            return
        }
        let selection = sourceSelectedRange
        if selection.length > 0 {
            performSourceEdit(range: selection, replacement: "")
            return
        }
        guard let storage = textStorage,
              let range = wordDeletionRange(before: selection.location, in: storage) else { return }
        performSourceEdit(range: range, replacement: "")
    }

    public override func deleteWordForward(_ sender: Any?) {
        guard isEditable else { return }
        if hasActiveComposition {
            performInputMethodEdit { super.deleteWordForward(sender) }
            return
        }
        let selection = sourceSelectedRange
        if selection.length > 0 {
            performSourceEdit(range: selection, replacement: "")
            return
        }
        guard let storage = textStorage,
              let range = wordDeletionRange(after: selection.location, in: storage) else { return }
        performSourceEdit(range: range, replacement: "")
    }

    public override func deleteToBeginningOfLine(_ sender: Any?) {
        deleteToBoundary(sender, paragraph: false, beginning: true)
    }

    public override func deleteToEndOfLine(_ sender: Any?) {
        deleteToBoundary(sender, paragraph: false, beginning: false)
    }

    public override func deleteToBeginningOfParagraph(_ sender: Any?) {
        deleteToBoundary(sender, paragraph: true, beginning: true)
    }

    public override func deleteToEndOfParagraph(_ sender: Any?) {
        deleteToBoundary(sender, paragraph: true, beginning: false)
    }

    public override func insertNewline(_ sender: Any?) {
        guard isEditable else { return }
        if hasActiveComposition {
            performInputMethodEdit { super.insertNewline(sender) }
            return
        }

        let selection = sourceSelectedRange
        if selection.length == 0, let storage = textStorage,
           let continuation = listContinuation(at: selection.location, in: storage) {
            breakUndoCoalescing()
            performSourceEdit(range: continuation.replaceRange, replacement: continuation.insertion)
            breakUndoCoalescing()
            return
        }
        performSourceEdit(range: selection, replacement: "\n")
    }

    private func listContinuation(at offset: Int, in storage: NSTextStorage) -> ListContinuation? {
        let document = parsedDocument
        let blocks = document.root.children
        guard let firstEdit = firstUnparsedSourceEdit else {
            // Skip the list walk for ordinary prose. The last block on this
            // line still counts if cmark stopped before trailing spaces.
            guard let block = lastBlockStarting(in: blocks, atOrBefore: offset),
                  document.line(at: offset) <= document.line(at: max(block.range.location, block.range.upperBound - 1))
            else { return nil }
            switch block.content {
            case .list, .blockQuote, .callout, .footnoteDefinition:
                return ListEditing.continuation(document, at: offset)
            default:
                return nil
            }
        }

        let prefixEnd = max(0, min(firstEdit, offset) - 1)
        let block = lastBlockStarting(in: blocks, atOrBefore: prefixEnd)
        let anchor: MDBlock?
        if let block, block.content.isList {
            anchor = lastBlockStarting(in: block.children, atOrBefore: prefixEnd) ?? block
        } else {
            anchor = block
        }
        let start = document.lineStarts[document.line(at: anchor?.range.location ?? 0) - 1]

        let contextLimit = 4_096
        let lineEnd = paragraphRange(containing: offset).upperBound
        let limit = min(storage.length, offset + contextLimit)
        let end = limit == storage.length ? limit : paragraphRange(containing: limit).location
        guard offset - start <= contextLimit, lineEnd <= end, offset < end || end == storage.length else { return nil }

        let text = (storage.string as NSString).substring(with: NSRange(location: start, length: end - start))
        var options = ParseOptions.default
        options.detectFrontMatter = start == 0
        let local = MarkdownParser.parse(text, options: options)
        guard var continuation = ListEditing.continuation(local, at: offset - start) else { return nil }
        if continuation.replaceRange.length > 0, end < storage.length {
            let tail = (text as NSString).substring(from: lineEnd - start)
            guard !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        }
        continuation.replaceRange.location += start
        return continuation
    }

    private func lastBlockStarting(in blocks: [MDBlock], atOrBefore offset: Int) -> MDBlock? {
        var lower = 0
        var upper = blocks.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if blocks[middle].range.location <= offset { lower = middle + 1 }
            else { upper = middle }
        }
        return lower > 0 ? blocks[lower - 1] : nil
    }

    public override func insertTab(_ sender: Any?) {
        guard isEditable else { return }
        if hasActiveComposition {
            performInputMethodEdit { super.insertTab(sender) }
            return
        }
        performSourceEdit(range: sourceSelectedRange, replacement: "\t")
    }

    public override func paste(_ sender: Any?) {
        applyPaste(mode: .smart)
    }

    @objc public func pasteAsMarkdown(_ sender: Any?) {
        applyPaste(mode: .markdown)
    }

    @objc public func pasteAndMatchStyle(_ sender: Any?) {
        applyPaste(mode: .matchStyle)
    }

    public var canPasteFromGeneralPasteboard: Bool {
        isEditable && !hasActiveComposition && MarkdownSmartPaste.hasInsertablePayload(on: .general)
    }

    func applyPaste(mode pasteMode: MarkdownPasteMode, from pasteboard: NSPasteboard = .general) {
        guard isEditable, !hasActiveComposition,
              let payload = MarkdownSmartPaste.payload(from: pasteboard, mode: pasteMode) else { return }
        if case .image = payload {
            NSSound.beep()
            return
        }
        let range = sourceSelectedRange
        let selection = sourceText(in: range)
        let context = MarkdownSmartPaste.context(for: range, in: parsedDocument, mode: mode)
        let replacement = MarkdownSmartPaste.replacement(
            for: payload, selection: selection, context: context, mode: pasteMode)
        let provenance: String
        switch pasteMode {
        case .smart: provenance = "Paste"
        case .markdown: provenance = "Paste as Markdown"
        case .matchStyle: provenance = "Paste and Match Style"
        }
        performSourceEdit(range: range, replacement: replacement, provenance: provenance)
    }

    private func sourceText(in range: NSRange) -> String {
        guard let storage = textStorage, range.location >= 0,
              range.upperBound <= storage.length else { return "" }
        return storage.attributedSubstring(from: range).string
    }

    private func deleteToBoundary(
        _ sender: Any?,
        paragraph: Bool,
        beginning: Bool
    ) {
        guard isEditable else { return }
        if hasActiveComposition {
            performInputMethodEdit {
                if paragraph {
                    if beginning {
                        super.deleteToBeginningOfParagraph(sender)
                    } else {
                        super.deleteToEndOfParagraph(sender)
                    }
                } else if beginning {
                    super.deleteToBeginningOfLine(sender)
                } else {
                    super.deleteToEndOfLine(sender)
                }
            }
            return
        }
        let selection = sourceSelectedRange
        if selection.length > 0 {
            performSourceEdit(range: selection, replacement: "")
            return
        }
        guard let storage = textStorage else { return }
        let string = storage.string as NSString
        let caret = min(max(selection.location, 0), string.length)
        let containing = NSRange(location: caret, length: 0)
        let boundary = paragraph ? string.paragraphRange(for: containing) : string.lineRange(for: containing)
        let range: NSRange
        if beginning {
            range = NSRange(location: boundary.location, length: caret - boundary.location)
        } else {
            let end = paragraph
                ? boundary.upperBound
                : RangeSet.contentEnd(ofParagraph: boundary, text: string)
            range = NSRange(location: caret, length: end - caret)
        }
        guard range.length > 0 else { return }
        performSourceEdit(range: range, replacement: "")
    }

    private func wordDeletionRange(before caret: Int, in storage: NSTextStorage) -> NSRange? {
        let string = storage.string as NSString
        let clampedCaret = min(max(caret, 0), string.length)
        guard clampedCaret > 0 else { return nil }

        var word: NSRange?
        string.enumerateSubstrings(
            in: NSRange(location: 0, length: clampedCaret),
            options: [.byWords, .reverse]
        ) { _, range, _, stop in
            word = range
            stop.pointee = true
        }
        if let word, word.location < clampedCaret {
            return NSRange(location: word.location, length: clampedCaret - word.location)
        }
        return deletionRange(before: clampedCaret, in: storage)
    }

    private func wordDeletionRange(after caret: Int, in storage: NSTextStorage) -> NSRange? {
        let string = storage.string as NSString
        let clampedCaret = min(max(caret, 0), string.length)
        guard clampedCaret < string.length else { return nil }

        var word: NSRange?
        string.enumerateSubstrings(
            in: NSRange(location: clampedCaret, length: string.length - clampedCaret),
            options: [.byWords]
        ) { _, range, _, stop in
            word = range
            stop.pointee = true
        }
        if let word {
            return NSRange(location: clampedCaret, length: word.upperBound - clampedCaret)
        }
        return deletionRange(after: clampedCaret, in: storage)
    }

    private func deletionRange(before caret: Int, in storage: NSTextStorage) -> NSRange {
        if let hidden = currentDisplayMap.substitutionEnding(at: caret), hidden.isHidden {
            return hidden.sourceRange
        }
        return (storage.string as NSString).rangeOfComposedCharacterSequence(at: caret - 1)
    }

    private func deletionRange(after caret: Int, in storage: NSTextStorage) -> NSRange {
        if let hidden = currentDisplayMap.substitutionStarting(at: caret), hidden.isHidden {
            return hidden.sourceRange
        }
        return (storage.string as NSString).rangeOfComposedCharacterSequence(at: caret)
    }

    public override func copy(_ sender: Any?) {
        _ = writeSelection(to: .general, types: [])
    }

    public override func cut(_ sender: Any?) {
        cutSelection(to: .general)
    }

    func cutSelection(to pasteboard: NSPasteboard) {
        let range = sourceSelectedRange
        guard isEditable, !hasActiveComposition, range.length > 0 else { return }
        let markdownRange = losslessMarkdownRange(forVisibleSourceRange: range)
        guard writeSelection(range, markdownRange: markdownRange, to: pasteboard) else { return }
        performSourceEdit(range: markdownRange, replacement: "")
    }

    public override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        let range = sourceSelectedRange
        guard range.length > 0 else { return false }
        return writeSelection(range, markdownRange: losslessMarkdownRange(forVisibleSourceRange: range), to: pboard)
    }

    private func writeSelection(_ range: NSRange, markdownRange: NSRange, to pboard: NSPasteboard) -> Bool {
        guard range.length > 0, let storage = textStorage,
              markdownRange.location >= 0, markdownRange.location <= storage.length,
              markdownRange.length > 0, markdownRange.length <= storage.length - markdownRange.location
        else { return false }
        let markdown = storage.attributedSubstring(from: markdownRange).string
        let rich = exportableAttributedString(range: range)
        // Stage the lossless and visible representations together. In particular,
        // Cut may only remove the original after the pasteboard accepted the item.
        let item = NSPasteboardItem()
        guard item.setString(rich.string, forType: .string),
              item.setString(markdown, forType: .downrightMarkdown) else { return false }
        item.setString(ClipboardSemanticHTML.render(markdown: markdown), forType: .html)
        if let data = rich.rtf(from: NSRange(location: 0, length: rich.length), documentAttributes: [:]) {
            item.setData(data, forType: .rtf)
        }
        pboard.clearContents()
        return pboard.writeObjects([item])
    }

    private func losslessMarkdownRange(forVisibleSourceRange range: NSRange) -> NSRange {
        let map = currentDisplayMap
        guard map.substitutionEnding(at: range.location)?.isHidden == true
                || map.substitutionStarting(at: range.upperBound)?.isHidden == true,
              let storage = textStorage,
              storage.string.utf16.elementsEqual(parsedDocument.text.utf16)
        else { return range }

        var result = range

        func includeMarkers(content: NSRange, leading: NSRange?, trailing: NSRange?) {
            guard content.length > 0, content.location >= result.location,
                  content.upperBound <= result.upperBound else { return }
            if let leading, leading.upperBound == result.location,
               let substitution = map.substitutionEnding(at: result.location),
               substitution.isHidden, substitution.sourceRange == leading {
                result = result.union(leading)
            }
            if let trailing, trailing.location == result.upperBound,
               let substitution = map.substitutionStarting(at: result.upperBound),
               substitution.isHidden, substitution.sourceRange == trailing {
                result = result.union(trailing)
            }
        }

        func reachesEdge(_ candidate: NSRange) -> Bool {
            candidate.touches(offset: range.location) || candidate.touches(offset: range.upperBound)
        }

        func includeInline(_ span: InlineSpan) {
            guard reachesEdge(span.range) else { return }
            span.children.forEach(includeInline)
            includeMarkers(content: span.contentRange, leading: span.leadingMarkerRange, trailing: span.trailingMarkerRange)
        }

        func includeBlock(_ block: MDBlock) {
            guard reachesEdge(block.range) else { return }
            block.children.forEach(includeBlock)
            block.inlines.forEach(includeInline)
            if case .table(let table) = block.content {
                for row in table.rows where reachesEdge(row.range) {
                    for cell in row.cells where reachesEdge(cell.range) {
                        cell.inlines.forEach(includeInline)
                    }
                }
            }
            includeMarkers(content: block.contentRange, leading: block.markerRange, trailing: block.trailingMarkerRange)
        }

        includeBlock(parsedDocument.root)
        return result
    }

    public func attributedStringForRichTextCopy(range: NSRange) -> NSAttributedString {
        guard let storage = textStorage else { return NSAttributedString() }
        let lo = max(0, min(range.location, storage.length))
        let hi = max(lo, min(range.upperBound, storage.length))
        guard hi > lo else { return NSAttributedString() }

        let out = NSMutableAttributedString()
        var cursor = lo
        for sub in currentDisplayMap.substitutions
        where sub.sourceRange.location >= lo && sub.sourceRange.upperBound <= hi {
            if sub.sourceRange.location > cursor {
                out.append(storage.attributedSubstring(
                    from: NSRange(location: cursor, length: sub.sourceRange.location - cursor)))
            }
            if let replacement = sub.resolvedReplacement(in: storage) { out.append(replacement) }
            cursor = sub.sourceRange.upperBound
        }
        if cursor < hi {
            out.append(storage.attributedSubstring(from: NSRange(location: cursor, length: hi - cursor)))
        }

        let whole = NSRange(location: 0, length: out.length)
        var links: [(NSRange, URL)] = []
        out.enumerateAttribute(.drLink, in: whole) { value, range, _ in
            if let destination = value as? String, let url = URL(string: destination) {
                links.append((range, url))
            }
        }
        for key in MarkdownTextView.privateAttributeKeys { out.removeAttribute(key, range: whole) }
        for (range, url) in links { out.addAttribute(.link, value: url, range: range) }
        return out
    }

    private static let layoutFillers: Set<unichar> = [0x2060, 0x200B, 0xFEFF]

    public func exportableAttributedString(range: NSRange) -> NSAttributedString {
        let out = NSMutableAttributedString(
            attributedString: attributedStringForRichTextCopy(range: range)
        )
        let text = out.string as NSString
        var fillerRuns: [NSRange] = []
        var runStart: Int?
        for index in 0..<text.length {
            if Self.layoutFillers.contains(text.character(at: index)) {
                if runStart == nil { runStart = index }
            } else if let start = runStart {
                fillerRuns.append(NSRange(location: start, length: index - start))
                runStart = nil
            }
        }
        if let start = runStart {
            fillerRuns.append(NSRange(location: start, length: text.length - start))
        }
        for run in fillerRuns.reversed() { out.deleteCharacters(in: run) }
        return out
    }

    static let privateAttributeKeys: [NSAttributedString.Key] = [
        .drHidden, .drMarker, .drFragment, .drHeading, .drLink, .drPathToken,
        .drPathExists, .drCheckbox, .drChange, .drReference, .drElided, .drGutterMarker,
        .drSearchHit, .drCurrentSearchHit, .drSpeechHighlight, .drInlineCode,
        .drSourceFocus,
    ]

    public func renderedStringForSpeech(sourceRange: NSRange) -> String {
        speechProjection(sourceRange: sourceRange).text
    }

    public func sourceRangeForSpeechRange(_ renderedRange: NSRange, within sourceRange: NSRange) -> NSRange? {
        guard renderedRange.location >= 0, renderedRange.length >= 0 else { return nil }
        let projection = speechProjection(sourceRange: sourceRange)
        guard renderedRange.upperBound <= projection.speechToTextKit.count else { return nil }
        let base = currentDisplayMap.textKitOffset(forSource: sourceRange.location)
        let textKitStart: Int
        let textKitEnd: Int
        if renderedRange.length == 0 {
            textKitStart = renderedRange.location < projection.speechToTextKit.count
                ? projection.speechToTextKit[renderedRange.location]
                : (projection.speechToTextKit.last.map { $0 + 1 } ?? 0)
            textKitEnd = textKitStart
        } else {
            textKitStart = projection.speechToTextKit[renderedRange.location]
            textKitEnd = projection.speechToTextKit[renderedRange.upperBound - 1] + 1
        }
        let textKitRange = NSRange(location: base + textKitStart, length: textKitEnd - textKitStart)
        let mapped = currentDisplayMap.sourceRange(forTextKit: textKitRange)
        guard mapped.location >= sourceRange.location, mapped.upperBound <= sourceRange.upperBound else { return nil }
        return mapped
    }

    private func speechProjection(sourceRange: NSRange) -> (text: String, speechToTextKit: [Int]) {
        let attributed = attributedStringForRichTextCopy(range: sourceRange)
        let ns = attributed.string as NSString
        var scalars: [UniChar] = []
        var map: [Int] = []
        scalars.reserveCapacity(ns.length)
        map.reserveCapacity(ns.length)
        for index in 0..<ns.length {
            let unit = ns.character(at: index)
            if unit == 0x2060 || unit == 0x200B || unit == 0xFEFF { continue }
            scalars.append(unit)
            map.append(index)
        }
        return (String(utf16CodeUnits: scalars, count: scalars.count), map)
    }

    public func imageForSelection(_ range: NSRange) -> NSImage? {
        guard let start = rect(forOffset: range.location), let end = rect(forOffset: range.upperBound) else {
            return nil
        }
        var union = start.union(end)
        union.origin.x = 0
        union.size.width = bounds.width
        union = union.insetBy(dx: 0, dy: -6)
        guard union.width > 1, union.height > 1,
              let rep = bitmapImageRepForCachingDisplay(in: union) else { return nil }
        cacheDisplay(in: union, to: rep)
        let image = NSImage(size: union.size)
        image.addRepresentation(rep)
        return image
    }
}

extension MarkdownTextView {

    /// `.fileURL` covers Finder, Preview, and any app that drags a real file.
    /// The four image types cover the other half of the story — an image
    /// dragged straight out of a browser or a preview window arrives as bytes
    /// with no file behind them at all.  They are `CapturedImage`'s
    /// passthrough set plus TIFF, which is what AppKit itself hands over when
    /// the source app offers nothing more specific.
    static let documentDropTypes: [NSPasteboard.PasteboardType] = [
        .fileURL, .png, .tiff,
        NSPasteboard.PasteboardType("public.jpeg"),
        NSPasteboard.PasteboardType("public.heic"),
    ]

    /// `NSTextView` recomputes its drag registration whenever editability or
    /// `importsGraphics` changes — which happens on every mode switch, because
    /// `applyModeChrome` assigns `isEditable` from the mode's policy.  Adding
    /// our types in the initialiser instead would work exactly once and then
    /// be silently wiped the first time the reader pressed ⇧⌘E.  Overriding
    /// the method AppKit calls is the only registration that survives.
    public override func updateDragTypeRegistration() {
        super.updateDragTypeRegistration()
        let ours = MarkdownTextView.documentDropTypes
        var types = registeredDraggedTypes.filter { !ours.contains($0) }
        if isEditable { types += ours }
        // `registerForDraggedTypes([])` is not the same as unregistering —
        // AppKit treats the empty array as "nothing to add" and leaves the
        // previous list in place, which is how a surface that had just become
        // read-only kept advertising itself as a drop target.
        if types.isEmpty {
            unregisterDraggedTypes()
        } else {
            registerForDraggedTypes(types)
        }
    }

    private func drop(for sender: NSDraggingInfo) -> DocumentDrop {
        DocumentDrop(
            pasteboard: sender.draggingPasteboard,
            sourceOffset: sourceOffset(at: convert(sender.draggingLocation, from: nil))
        )
    }

    private func canCopyDocumentDrop(_ sender: NSDraggingInfo) -> Bool {
        isEditable && !hasActiveComposition && sender.draggingSourceOperationMask.contains(.copy)
    }

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        previousDropSample = nil
        guard !hasActiveComposition else {
            claimsActiveDrag = false
            setDropInsertionOffset(nil)
            return []
        }
        let candidate = drop(for: sender)
        claimsActiveDrag = isEditable
            && markdownDelegate?.markdownTextView(self, canAcceptDrop: candidate) == true
        guard claimsActiveDrag else {
            setDropInsertionOffset(nil)
            return super.draggingEntered(sender)
        }
        guard canCopyDocumentDrop(sender) else { setDropInsertionOffset(nil); return [] }
        interruptAnimatedScroll()
        previousDropSample = ProcessInfo.processInfo.systemUptime
        setDropInsertionOffset(candidate.sourceOffset)
        return .copy
    }

    public override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard claimsActiveDrag else { return super.draggingUpdated(sender) }
        guard canCopyDocumentDrop(sender) else {
            previousDropSample = nil
            setDropInsertionOffset(nil)
            return []
        }
        scrollForDocumentDrop(near: convert(sender.draggingLocation, from: nil),
                              now: ProcessInfo.processInfo.systemUptime)
        setDropInsertionOffset(drop(for: sender).sourceOffset)
        return .copy
    }

    public override func draggingExited(_ sender: NSDraggingInfo?) {
        setDropInsertionOffset(nil)
        guard claimsActiveDrag else {
            super.draggingExited(sender)
            return
        }
        claimsActiveDrag = false
    }

    public override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard claimsActiveDrag else { return super.prepareForDragOperation(sender) }
        guard canCopyDocumentDrop(sender) else { setDropInsertionOffset(nil); return false }
        return true
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard claimsActiveDrag else { return super.performDragOperation(sender) }
        // Resolve the position one last time from the release point rather
        // than trusting the last `draggingUpdated`: AppKit coalesces drag
        // updates, and on a fast flick the release can land a line or two
        // past the last position the caret was drawn at.
        setDropInsertionOffset(nil)
        claimsActiveDrag = false
        guard canCopyDocumentDrop(sender) else { return false }
        return markdownDelegate?.markdownTextView(self, didAcceptDrop: drop(for: sender)) == true
    }

    public override func draggingEnded(_ sender: NSDraggingInfo) {
        setDropInsertionOffset(nil)
        claimsActiveDrag = false
        super.draggingEnded(sender)
    }

    public override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        setDropInsertionOffset(nil)
        claimsActiveDrag = false
        super.concludeDragOperation(sender)
    }

    /// Moves the drop caret, repainting only the two lines it can have been on.
    ///
    /// A full `needsDisplay` here would redraw the whole visible page on every
    /// `draggingUpdated`, and AppKit sends those continuously while the
    /// pointer is inside the view even when it has not moved (§12).
    private func setDropInsertionOffset(_ offset: Int?) {
        guard offset != dropInsertionOffset else { return }
        let previous = dropInsertionOffset
        dropInsertionOffset = offset
        for candidate in [previous, offset] {
            guard let candidate, let rect = dropCaretRect(at: candidate) else {
                foregroundInvalidationHandler?(nil)
                return
            }
            foregroundInvalidationHandler?(rect.insetBy(dx: -3, dy: -3))
        }
    }

    private func dropCaretRect(at sourceOffset: Int) -> NSRect? {
        let width: CGFloat = 2
        if let rect = rect(forOffset: sourceOffset) {
            return NSRect(x: rect.minX - width / 2, y: rect.minY, width: width, height: rect.height)
        }
        guard sourceOffset > 0, let rect = rect(forOffset: sourceOffset - 1) else { return nil }
        return NSRect(x: rect.maxX - width / 2, y: rect.minY, width: width, height: rect.height)
    }

    func drawDropInsertionCaret(in dirtyRect: NSRect) {
        guard let offset = dropInsertionOffset, let rect = dropCaretRect(at: offset),
              rect.intersects(dirtyRect) else { return }
        styleSheet.accent.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1).fill()
    }
}

extension MarkdownTextView {

    /// AppKit turns a force click into `quickLook(with:)` —
    /// `quickLookWithEvent:` in Objective-C, which is the name everything
    /// written about this uses.  The pressure stages themselves are
    /// `NSTextView`'s business and are deliberately left alone: implementing
    /// `pressureChange(with:)` here would mean taking over the gesture
    /// recognition that produces this call in the first place, for no gain.
    /// Falling through to `super` is the important half.  A force click on an
    /// ordinary word is the standard macOS Look Up popover, and `NSTextView`
    /// gives us that for free as long as we hand back every click that is not
    /// aimed at something we can preview.
    public override func quickLook(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let target = quickLookTarget(at: point),
           markdownDelegate?.markdownTextView(self, wantsQuickLookFor: target) == true {
            return
        }
        super.quickLook(with: event)
    }

    func quickLookTarget(at point: NSPoint) -> ContextTarget? {
        let offset = sourceOffset(at: point)
        return previewable(contextTarget(at: point, offset: offset))
            ?? previewableTarget(atSourceOffset: offset)
    }

    public func quickLookTargetAtSelection() -> ContextTarget? {
        let selection = sourceSelectedRange
        guard selection.length > 0 || primarySourceCaret != nil else { return nil }
        return previewableTarget(atSourceOffset: selection.location)
    }

    private func previewableTarget(atSourceOffset offset: Int) -> ContextTarget? {
        if let hit = attribute(.drPathToken, atSourceOffset: offset), let token = hit.value as? PathToken {
            return ContextTarget(kind: .pathToken(token), sourceRange: hit.range, hitOffset: offset)
        }
        if let payload = fragmentPayload(atSourceOffset: offset)?.payload, payload.kind == .image {
            return ContextTarget(
                kind: .image(payload.detail), sourceRange: payload.sourceRange, hitOffset: offset
            )
        }
        if let hit = attribute(.drLink, atSourceOffset: offset), let destination = hit.value as? String {
            return ContextTarget(kind: .link(destination), sourceRange: hit.range, hitOffset: offset)
        }
        return nil
    }

    func handleQuickLookSpace(_ event: NSEvent) -> Bool {
        guard !isEditable, event.keyCode == 49,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
              let target = quickLookTargetAtSelection() else { return false }
        return markdownDelegate?.markdownTextView(self, wantsQuickLookFor: target) == true
    }

    private func previewable(_ target: ContextTarget) -> ContextTarget? {
        switch target.kind {
        case .pathToken, .image, .link: return target
        case .heading, .codeBlock, .table, .selection, .plain: return nil
        }
    }
}
