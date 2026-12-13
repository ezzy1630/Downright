import AppKit
import MarkdownRender
import Testing

@testable import DownrightApp

/// The Document/Source control must stay readable in every combination of
/// window state, selection and appearance. The regression was system label
/// colours: translucent by design (label 0.85, secondary 0.50, tertiary 0.26)
/// and tuned for system backgrounds, so unselected + inactive text measured
/// 1.9:1 in light and 2.3:1 in dark on the control's pill.
@Suite("Presentation control contrast", .serialized)
@MainActor
struct PresentationControlContrastTests {
    private struct Case {
        let windowActive: Bool
        let selected: Bool
        let appearance: NSAppearance.Name

        var name: String {
            "\(appearance.rawValue) active=\(windowActive) selected=\(selected)"
        }
    }

    private let appearances: [NSAppearance.Name] = [.aqua, .darkAqua]

    private func sheet(_ name: NSAppearance.Name, theme: Theme = .fallback) -> StyleSheet {
        StyleSheet(theme: theme, appearance: NSAppearance(named: name)!)
    }

    private func ratio(_ color: NSColor, sheet: StyleSheet) -> CGFloat {
        ToolbarPresentationPalette.contrast(
            color,
            over: ChromeGlass.opaqueFallbackColor(sheet, tint: .control)
        )
    }

    @Test func everyStateMeetsItsFloorInBothAppearances() {
        for name in appearances {
            let sheet = sheet(name)
            for windowActive in [true, false] {
                for selected in [true, false] {
                    let color = ToolbarPresentationPalette.titleColor(
                        sheet: sheet,
                        windowActive: windowActive,
                        selected: selected,
                        increaseContrast: false
                    )
                    let target = ToolbarPresentationPalette.targetContrast(
                        windowActive: windowActive,
                        selected: selected,
                        increaseContrast: false
                    )
                    let measured = ratio(color, sheet: sheet)
                    #expect(
                        measured >= target,
                        "\(name.rawValue) active=\(windowActive) selected=\(selected): \(measured) < \(target)"
                    )
                }
            }
        }
    }

    @Test func selectionStaysVisibleInEveryAppearance() {
        for name in appearances {
            let sheet = sheet(name)
            for windowActive in [true, false] {
                let active = ToolbarPresentationPalette.titleColor(
                    sheet: sheet, windowActive: windowActive, selected: true,
                    increaseContrast: false
                )
                let inactive = ToolbarPresentationPalette.titleColor(
                    sheet: sheet, windowActive: windowActive, selected: false,
                    increaseContrast: false
                )
                #expect(
                    ratio(active, sheet: sheet) > ratio(inactive, sheet: sheet) + 0.5,
                    "\(name.rawValue) active=\(windowActive): the selected segment must read stronger"
                )
            }
        }
    }

    @Test func theColoursAreOpaqueSoTheGlassCannotChangeThem() {
        for name in appearances {
            let sheet = sheet(name)
            for windowActive in [true, false] {
                for selected in [true, false] {
                    let color = ToolbarPresentationPalette.titleColor(
                        sheet: sheet, windowActive: windowActive, selected: selected,
                        increaseContrast: false
                    )
                    #expect(
                        color.usingColorSpace(.sRGB)?.alphaComponent == 1,
                        "\(name.rawValue) active=\(windowActive) selected=\(selected): translucent text over glass is what made contrast unpredictable"
                    )
                }
            }
        }
    }

    @Test func increaseContrastLiftsEveryStateToSeven() {
        for name in appearances {
            let sheet = sheet(name)
            for windowActive in [true, false] {
                for selected in [true, false] {
                    let color = ToolbarPresentationPalette.titleColor(
                        sheet: sheet, windowActive: windowActive, selected: selected,
                        increaseContrast: true
                    )
                    #expect(
                        ratio(color, sheet: sheet) >= 7,
                        "\(name.rawValue) active=\(windowActive) selected=\(selected)"
                    )
                }
            }
        }
    }

    @Test func theNamedThemesPassTheSameFloors() {
        let names = ["Paper Light", "Warm Dark"]
        let themes = ThemeStore.shared.themes.filter { names.contains($0.name) }
        guard !themes.isEmpty else { return }
        for theme in themes {
            for appearance in appearances {
                let sheet = StyleSheet(theme: theme, appearance: NSAppearance(named: appearance)!)
                for windowActive in [true, false] {
                    for selected in [true, false] {
                        let color = ToolbarPresentationPalette.titleColor(
                            sheet: sheet, windowActive: windowActive, selected: selected,
                            increaseContrast: false
                        )
                        let target = ToolbarPresentationPalette.targetContrast(
                            windowActive: windowActive, selected: selected, increaseContrast: false
                        )
                        #expect(
                            ratio(color, sheet: sheet) >= target,
                            "\(theme.name) \(appearance.rawValue) active=\(windowActive) selected=\(selected)"
                        )
                    }
                }
            }
        }
    }
}
