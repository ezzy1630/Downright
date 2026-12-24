import AppKit
import MarkdownRender

@MainActor
final class SearchInspectorView: NSView, FloatingContentMeasuring {
    let findBar: FindBarView

    var fittedContentHeight: CGFloat {
        results == nil ? fittingSize.height : PanelMetrics.scrollingPanelHeight
    }
    var minimumFloatingContentHeight: CGFloat {
        results == nil ? 0 : PanelMetrics.scrollingPanelMinimumHeight
    }

    var styleSheet: StyleSheet {
        didSet {
            backdrop.styleSheet = styleSheet
            findBar.styleSheet = styleSheet
            guidance.textColor = styleSheet.textFaint
        }
    }

    var showsReplace: Bool {
        get { findBar.showsReplace }
        set {
            findBar.showsReplace = newValue
            let target = newValue ? Metrics.replaceBarHeight : Metrics.findBarHeight
            guard findHeight.constant != target else { return }
            guard window != nil, !styleSheet.reduceMotion else {
                findHeight.constant = target
                return
            }
            Motion.run(reduceMotion: false, duration: Motion.standard, curve: .structural) { _ in
                self.findHeight.animator().constant = target
                self.layoutSubtreeIfNeeded()
            }
        }
    }

    private enum Metrics {
        static let findBarHeight: CGFloat = 52
        static let replaceBarHeight: CGFloat = 88
    }

    private let backdrop: PanelBackdrop
    private let guidance = NSTextField(wrappingLabelWithString:
        L10n.tr("Matches are highlighted in the document. Press Return for the next match and Shift-Return for the previous match.")
    )
    private let resultHost = NSView()
    private var findHeight: NSLayoutConstraint!
    private weak var results: NSView?

    init(styleSheet: StyleSheet = .current) {
        self.styleSheet = styleSheet
        backdrop = PanelBackdrop(styleSheet: styleSheet)
        findBar = FindBarView(styleSheet: styleSheet, presentation: .inspector)
        super.init(frame: .zero)

        installBackdrop(backdrop)

        findBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(findBar)

        guidance.font = PanelFont.secondary
        guidance.textColor = styleSheet.textFaint
        guidance.maximumNumberOfLines = 0
        guidance.translatesAutoresizingMaskIntoConstraints = false
        resultHost.addSubview(guidance)

        resultHost.translatesAutoresizingMaskIntoConstraints = false
        addSubview(resultHost)

        findHeight = findBar.heightAnchor.constraint(equalToConstant: Metrics.findBarHeight)
        NSLayoutConstraint.activate([
            findBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            findBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            findBar.topAnchor.constraint(equalTo: topAnchor),
            findHeight,
            resultHost.leadingAnchor.constraint(equalTo: leadingAnchor),
            resultHost.trailingAnchor.constraint(equalTo: trailingAnchor),
            resultHost.topAnchor.constraint(equalTo: findBar.bottomAnchor),
            resultHost.bottomAnchor.constraint(equalTo: bottomAnchor),
            guidance.leadingAnchor.constraint(equalTo: resultHost.leadingAnchor, constant: PanelMetrics.inset),
            guidance.trailingAnchor.constraint(equalTo: resultHost.trailingAnchor, constant: -PanelMetrics.inset),
            guidance.topAnchor.constraint(equalTo: resultHost.topAnchor, constant: 12),
        ])

        setAccessibilityRole(.group)
        setAccessibilityLabel(L10n.tr("Search"))
    }

    required init?(coder: NSCoder) { nil }

    func setResults(_ view: NSView?) {
        if let view, results === view, view.superview === resultHost {
            guidance.isHidden = true
            return
        }
        results?.removeFromSuperview()
        results = view
        guidance.isHidden = view != nil
        guard let view else { return }
        view.translatesAutoresizingMaskIntoConstraints = false
        resultHost.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: resultHost.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: resultHost.trailingAnchor),
            view.topAnchor.constraint(equalTo: resultHost.topAnchor),
            view.bottomAnchor.constraint(equalTo: resultHost.bottomAnchor),
        ])
    }
}
