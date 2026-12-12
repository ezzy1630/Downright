import AppKit
import MarkdownRender

extension NSWindow {
    func applyThemeAppearance(for theme: Theme) {
        let wanted: NSAppearance?
        if Preferences.shared.values.followsSystemAppearance {
            wanted = nil
        } else {
            switch theme.appearance {
            case .light: wanted = NSAppearance(named: .aqua)
            case .dark: wanted = NSAppearance(named: .darkAqua)
            case .auto: wanted = nil
            }
        }
        // Callers apply this from `viewDidChangeEffectiveAppearance`, which an
        // assignment here would re-enter.  Settling for the value already in
        // place ends that on the first pass.
        guard wanted?.name != appearance?.name else { return }
        appearance = wanted
    }
}
