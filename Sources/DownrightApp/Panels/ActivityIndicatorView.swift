import AppKit

final class ActivityIndicatorView: NSView {
    private let spinner = NSProgressIndicator()
    private var revealWorkItem: DispatchWorkItem?

    var onVisibilityChange: ((Bool) -> Void)?

    override var intrinsicContentSize: NSSize {
        // Hidden toolbar items are still auto-measured by AppKit; a zero size
        // logs an ambiguous-layout warning on every launch. 1×1 is invisible
        // yet unambiguous, and keeps the hidden collapse to a hairline.
        isHidden ? NSSize(width: 1, height: 1) : NSSize(width: 18, height: 18)
    }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 18, height: 18))
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 14),
            spinner.heightAnchor.constraint(equalToConstant: 14),
        ])
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel(L10n.tr("Working"))
    }

    required init?(coder: NSCoder) { nil }

    func begin() {
        revealWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.setVisible(true)
            self.spinner.startAnimation(nil)
        }
        revealWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    func end() {
        revealWorkItem?.cancel()
        revealWorkItem = nil
        spinner.stopAnimation(nil)
        setVisible(false)
    }

    private func setVisible(_ visible: Bool) {
        let hide = !visible
        guard isHidden != hide else { return }
        isHidden = hide
        invalidateIntrinsicContentSize()
        onVisibilityChange?(hide)
    }
}
