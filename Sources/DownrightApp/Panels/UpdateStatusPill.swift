import AppKit
import MarkdownRender

@MainActor
final class UpdateStatusPill: NSButton {
    enum Presentation {
        case standard
        case compactWarning
    }

    private enum Metrics {
        static let height: CGFloat = 26
        static let cornerRadius: CGFloat = 13
        static let horizontalPadding: CGFloat = 11
        static let iconSize: CGFloat = 13
        static let compactWarningWidth: CGFloat = 34
    }

    private let presentation: Presentation
    private let shell = NSView()
    private let feedbackLayer = CALayer()
    private var interaction: ToolbarChromePolicy.InteractionState = .idle {
        didSet {
            guard interaction != oldValue else { return }
            applyFeedback()
        }
    }
    private var trackingArea: NSTrackingArea?
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let progressIndicator = NSProgressIndicator()
    private var widthConstraint: NSLayoutConstraint!
    private var stateObserver: NSObjectProtocol?
    private var sheet: StyleSheet
    private var currentModel: UpdatePillModel?
    private let emphasisLayer = CALayer()
    private var hoverNotesWork: DispatchWorkItem?
    private var notesPopover: UpdateNotesPopover?

    override var intrinsicContentSize: NSSize {
        guard let currentModel, currentModel != UpdatePillModel.hidden else {
            // Absent-but-in-the-toolbar: a zero width makes AppKit log an
            // ambiguous-layout warning on every launch. 1 is invisible yet
            // unambiguous; the pill's own width constraint collapses it.
            return NSSize(width: 1, height: Metrics.height)
        }
        if presentation == .compactWarning, currentModel == .warning {
            return NSSize(width: Metrics.compactWarningWidth, height: Metrics.height)
        }
        // NSTextField's attributed-string measurement can under-report a
        // fallback glyph such as the warning copy at small sizes. fittingSize
        // reflects the actual cell layout; retain the explicit measurement as
        // a lower-bound guard for custom fonts/themes.
        let textWidth = ceil(max(
            label.fittingSize.width,
            label.attributedStringValue.size().width
        )) + 2
        let iconWidth: CGFloat = {
            if case .progress = currentModel { return Metrics.iconSize + 3 }
            return Metrics.iconSize + 3
        }()
        return NSSize(width: Metrics.horizontalPadding * 2 + iconWidth + textWidth, height: Metrics.height)
    }

    init(presentation: Presentation = .standard) {
        self.presentation = presentation
        self.sheet = UpdateStatusPill.makeSheet()
        super.init(frame: .zero)
        wantsLayer = true

        shell.translatesAutoresizingMaskIntoConstraints = false
        shell.wantsLayer = true
        shell.layer?.cornerRadius = Metrics.cornerRadius
        shell.layer?.cornerCurve = .continuous
        feedbackLayer.cornerRadius = Metrics.cornerRadius
        feedbackLayer.cornerCurve = .continuous
        feedbackLayer.opacity = 0
        shell.layer?.addSublayer(feedbackLayer)
        emphasisLayer.cornerRadius = Metrics.cornerRadius
        emphasisLayer.cornerCurve = .continuous
        emphasisLayer.opacity = 0
        shell.layer?.addSublayer(emphasisLayer)
        addSubview(shell)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: Metrics.iconSize, weight: .medium)
        iconView.contentTintColor = .secondaryLabelColor
        shell.addSubview(iconView)

        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = PanelFont.system(11.5, weight: .semibold)
        label.maximumNumberOfLines = 1
        label.usesSingleLineMode = true
        label.isEditable = false
        label.isSelectable = false
        label.isBezeled = false
        label.drawsBackground = false
        label.lineBreakMode = .byTruncatingTail
        shell.addSubview(label)

        progressIndicator.translatesAutoresizingMaskIntoConstraints = false
        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false
        shell.addSubview(progressIndicator)

        isBordered = false
        title = ""
        setButtonType(.momentaryChange)
        focusRingType = .default
        target = self
        action = #selector(clicked(_:))
        setAccessibilityRole(.button)
        setAccessibilityHelp(L10n.tr("Downright update status"))
        toolTip = L10n.tr("Install the update and relaunch Downright")

        NSLayoutConstraint.activate([
            shell.leadingAnchor.constraint(equalTo: leadingAnchor),
            shell.trailingAnchor.constraint(equalTo: trailingAnchor),
            shell.topAnchor.constraint(equalTo: topAnchor),
            shell.bottomAnchor.constraint(equalTo: bottomAnchor),

            iconView.leadingAnchor.constraint(equalTo: shell.leadingAnchor, constant: Metrics.horizontalPadding),
            iconView.centerYAnchor.constraint(equalTo: shell.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: Metrics.iconSize),
            iconView.heightAnchor.constraint(equalToConstant: Metrics.iconSize),

            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 5),
            label.centerYAnchor.constraint(equalTo: shell.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: shell.trailingAnchor, constant: -Metrics.horizontalPadding),

            progressIndicator.leadingAnchor.constraint(equalTo: iconView.leadingAnchor),
            progressIndicator.centerYAnchor.constraint(equalTo: shell.centerYAnchor),
            progressIndicator.widthAnchor.constraint(equalToConstant: Metrics.iconSize + 2),
            progressIndicator.heightAnchor.constraint(equalToConstant: Metrics.iconSize + 2),
        ])

        widthConstraint = widthAnchor.constraint(equalToConstant: 0)
        widthConstraint.isActive = true
        heightAnchor.constraint(equalToConstant: Metrics.height).isActive = true
        setHidden(true, animated: false)

        stateObserver = NotificationCenter.default.addObserver(
            forName: UpdateCoordinator.stateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshFromCoordinator() }
        }
        refreshFromCoordinator()

        viewDidChangeEffectiveAppearance()
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    deinit {
        if let stateObserver { NotificationCenter.default.removeObserver(stateObserver) }
    }

    private static func makeSheet() -> StyleSheet {
        StyleSheet(theme: ThemeStore.shared.current, appearance: NSApp.effectiveAppearance)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        sheet = Self.makeSheet()
        refreshAppearance()
    }

    @objc private func clicked(_ sender: Any?) {
        dismissNotesPopover(animated: false)
        UpdateCoordinator.shared.userDidPressUpdateNow()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        feedbackLayer.frame = shell.bounds
        emphasisLayer.frame = shell.bounds
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshTrackingArea(&trackingArea, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect])
    }

    override func mouseEntered(with event: NSEvent) {
        interaction = .hover
        scheduleNotesPopover()
    }

    override func mouseExited(with event: NSEvent) {
        interaction = .idle
        hoverNotesWork?.cancel()
        hoverNotesWork = nil
    }

    private func scheduleNotesPopover() {
        hoverNotesWork?.cancel()
        hoverNotesWork = nil
        guard let currentModel, currentModel.offersInstall else { return }
        guard UpdateCoordinator.shared.pendingUpdate != nil, window != nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.presentNotesPopover() }
        }
        hoverNotesWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + UpdateNotesPopover.hoverInDelay, execute: work
        )
    }

    private func presentNotesPopover() {
        hoverNotesWork = nil
        guard interaction != .idle, let currentModel, currentModel.offersInstall else { return }
        let isReady: Bool
        if case .updateNow(_, let ready) = currentModel { isReady = ready } else { isReady = true }
        notesPopover = UpdateNotesPopover.present(
            from: self,
            metadata: UpdateCoordinator.shared.pendingUpdate,
            isReady: isReady,
            sheet: sheet
        )
        guard let notesPopover else { return }
        toolTip = nil
        notesPopover.onDismiss = { [weak self] in
            MainActor.assumeIsolated {
                self?.notesPopover = nil
                self?.refreshAppearance()
            }
        }
    }

    private func dismissNotesPopover(animated: Bool) {
        hoverNotesWork?.cancel()
        hoverNotesWork = nil
        notesPopover?.dismiss(animated: animated)
        notesPopover = nil
    }

    private func playArrivalEmphasis() {
        guard !sheet.reduceMotion else { return }
        emphasisLayer.backgroundColor = sheet.accent.cgColor
        let pulse = CAKeyframeAnimation(keyPath: "opacity")
        pulse.values = [0, sheet.increaseContrast ? 0.5 : 0.34, 0]
        pulse.keyTimes = [0, 0.34, 1]
        pulse.duration = Motion.emphasis * 4
        pulse.timingFunctions = [Motion.timing(.snap), Motion.timing(.easeOut)]
        emphasisLayer.add(pulse, forKey: "update-arrival")
    }

    override func mouseDown(with event: NSEvent) {
        interaction = .pressed
        super.mouseDown(with: event)
        interaction = bounds.contains(convert(event.locationInWindow, from: nil)) ? .hover : .idle
    }

    private func applyFeedback() {
        feedbackLayer.backgroundColor = sheet.text.cgColor
        let opacity = ToolbarChromePolicy.feedbackOpacity(
            for: interaction, increaseContrast: sheet.increaseContrast
        )
        guard !sheet.reduceMotion, window != nil else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            feedbackLayer.opacity = opacity
            CATransaction.commit()
            return
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = feedbackLayer.presentation()?.opacity ?? feedbackLayer.opacity
        fade.toValue = opacity
        fade.duration = interaction == .pressed
            ? ToolbarChromePolicy.pressInDuration
            : ToolbarChromePolicy.hoverDuration
        fade.timingFunction = ToolbarChromePolicy.timingFunction()
        feedbackLayer.add(fade, forKey: "feedback")
        feedbackLayer.opacity = opacity
    }

    private func refreshFromCoordinator() {
        let model = UpdateCoordinator.shared.pillModel
        let changed = model != currentModel
        let wasVisible = currentModel != UpdatePillModel.hidden
        currentModel = model
        refreshAppearance()
        guard changed else { return }
        let visible = model != UpdatePillModel.hidden
        isEnabled = visible
        if !(model?.offersInstall ?? false) { dismissNotesPopover(animated: true) }
        if visible, !wasVisible, NSApp.isActive,
           let window, window.isVisible, window.occlusionState.contains(.visible) {
            playArrivalEmphasis()
        }
        setAccessibilityLabel(accessibilityLabel(for: model))
        setAccessibilityValue(visible ? label.stringValue : "")
        if visible { isHidden = false }
        let reduce = sheet.reduceMotion
        // Collapse to 1pt, never 0: the toolbar auto-measures this view and a
        // zero-width frame logs an ambiguous-layout warning on every launch.
        let targetWidth: CGFloat = visible ? intrinsicContentSize.width : 1
        if reduce {
            widthConstraint.constant = targetWidth
            if !visible { isHidden = true }
            shell.alphaValue = visible ? 1 : 0
            layoutSubtreeIfNeeded()
        } else {
            widthConstraint.animator().constant = targetWidth
            shell.animator().alphaValue = visible ? 1 : 0
            if !visible {
                DispatchQueue.main.asyncAfter(deadline: .now() + Motion.standard) { [weak self] in
                    guard let self, self.currentModel == .hidden else { return }
                    self.isHidden = true
                }
            }
        }
    }

    private func refreshAppearance() {
        guard let model = currentModel else { return }
        let contrast = sheet.increaseContrast
        switch model {
        case .updateNow(let version, let isReady):
            iconView.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: L10n.tr("Update available"))
            iconView.contentTintColor = sheet.accent
            label.textColor = sheet.text
            label.stringValue = L10n.tr("Update Now")
            label.isHidden = false
            toolTip = if version.isEmpty {
                L10n.tr("Install the update and relaunch Downright")
            } else if isReady {
                L10n.tr("Install Downright %@ and relaunch", version)
            } else {
                L10n.tr("Download and install Downright %@, then relaunch", version)
            }
            progressIndicator.stopAnimation(nil)
            progressIndicator.isHidden = true
            iconView.isHidden = false
            shell.layer?.backgroundColor = sheet.surface
                .blended(withFraction: contrast ? 0.5 : 0.3, of: sheet.accent)?.cgColor
                ?? sheet.surface.cgColor
            shell.layer?.borderWidth = 0

        case .restartToUpdate:
            iconView.image = NSImage(systemSymbolName: "arrow.clockwise.circle.fill", accessibilityDescription: L10n.tr("Restart to update"))
            iconView.contentTintColor = sheet.accent
            label.textColor = sheet.text
            label.stringValue = L10n.tr("Restart to Update")
            label.isHidden = false
            toolTip = L10n.tr("Quit and reopen Downright to finish installing")
            progressIndicator.stopAnimation(nil)
            progressIndicator.isHidden = true
            iconView.isHidden = false
            shell.layer?.backgroundColor = sheet.surface
                .blended(withFraction: contrast ? 0.5 : 0.3, of: sheet.accent)?.cgColor
                ?? sheet.surface.cgColor
            shell.layer?.borderWidth = 0

        case .progress(let title, let fraction):
            label.textColor = sheet.textSecondary
            label.stringValue = title
            label.isHidden = false
            toolTip = L10n.tr("Show update progress")
            iconView.isHidden = true
            progressIndicator.isHidden = false
            if let fraction {
                progressIndicator.style = .bar
                progressIndicator.doubleValue = fraction * 100
            } else {
                progressIndicator.style = .spinning
                progressIndicator.startAnimation(nil)
            }
            shell.layer?.backgroundColor = sheet.surface.cgColor
            shell.layer?.borderWidth = contrast ? 1 : 0
            shell.layer?.borderColor = sheet.rule.cgColor

        case .warning:
            iconView.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: L10n.tr("Update failed"))
            let warning = sheet.calloutColor(.warning)
            iconView.contentTintColor = warning
            label.textColor = warning
            label.stringValue = L10n.tr("Update Failed")
            label.isHidden = presentation == .compactWarning
            toolTip = presentation == .compactWarning
                ? L10n.tr("Update failed — click for details")
                : L10n.tr("Open the update panel")
            progressIndicator.stopAnimation(nil)
            progressIndicator.isHidden = true
            iconView.isHidden = false
            if presentation == .compactWarning {
                shell.layer?.backgroundColor = warning
                    .panelAlpha(contrast ? 0.12 : 0.07, increaseContrast: false).cgColor
                shell.layer?.borderWidth = 1
                shell.layer?.borderColor = warning
                    .withAlphaComponent(contrast ? 0.55 : 0.32).cgColor
            } else {
                shell.layer?.backgroundColor = warning
                    .panelAlpha(contrast ? 0.22 : 0.12, increaseContrast: false).cgColor
                shell.layer?.borderWidth = contrast ? 1 : 0
                shell.layer?.borderColor = warning.cgColor
            }

        case .informational(let version):
            iconView.image = NSImage(systemSymbolName: "info.circle.fill", accessibilityDescription: L10n.tr("Update information"))
            toolTip = L10n.tr("Read about Downright %@", version)
            iconView.contentTintColor = sheet.accent
            label.textColor = sheet.textSecondary
            label.stringValue = L10n.tr("Update %@", version)
            label.isHidden = false
            progressIndicator.stopAnimation(nil)
            progressIndicator.isHidden = true
            iconView.isHidden = false
            shell.layer?.backgroundColor = sheet.surface.cgColor
            shell.layer?.borderWidth = contrast ? 1 : 0
            shell.layer?.borderColor = sheet.rule.cgColor
        }
        applyFeedback()
        needsDisplay = true
    }

    private func accessibilityLabel(for model: UpdatePillModel?) -> String {
        switch model {
        case .updateNow(let version, let isReady):
            if version.isEmpty { return L10n.tr("Update Now") }
            return isReady
                ? L10n.tr("Update Now. Downright %@ is ready to install", version)
                : L10n.tr("Update Now. Downright %@ is available", version)
        case .restartToUpdate: return L10n.tr("Update ready. Restart Downright to update")
        case .progress(let title, _): return title
        case .warning: return L10n.tr("Update failed. Open the update panel for details")
        case .informational(let version): return L10n.tr("Update %@ information", version)
        case .hidden, nil: return L10n.tr("No update status")
        }
    }

    private func setHidden(_ hidden: Bool, animated: Bool) {
        isHidden = hidden
        shell.alphaValue = hidden ? 0 : 1
        widthConstraint.constant = hidden ? 1 : intrinsicContentSize.width
    }
}
