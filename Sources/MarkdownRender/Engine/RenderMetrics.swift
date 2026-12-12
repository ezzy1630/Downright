import AppKit

public enum RenderMetrics {
    public static let gutterWidth: CGFloat = 44

    public static let revealSlack: CGFloat = 44

    public static let verticalInset: CGFloat = 36

    public static let codeBleed: CGFloat = 88

    public static let minimumProseWidth: CGFloat = 80

    public static let codeInsetX: CGFloat = 22
    public static let codeInsetY: CGFloat = 14
    public static let codeHeaderHeight: CGFloat = 36
    public static let codeRuleWidth: CGFloat = 2
    public static let codeCornerRadius: CGFloat = 10
    public static let codeTabColumns = 4
    public static let inlineCodeCornerRadius: CGFloat = 3

    public static let codeBlockGap: CGFloat = 8

    public static let taskBoxSide: CGFloat = 20
    public static let taskBoxGap: CGFloat = 11
    public static let taskBoxClearance: CGFloat = 4
    public static var taskMarkerColumn: CGFloat {
        taskBoxSide + taskBoxGap + taskBoxClearance
    }

    public static let taskBoxCornerRatio: CGFloat = 5.5 / 20
    public static let taskBoxStrokeRatio: CGFloat = 1.5 / 20
    public static let taskTickStrokeRatio: CGFloat = 2 / 20

    public static let taskTick: [CGPoint] = [
        CGPoint(x: 0.245, y: 0.500),
        CGPoint(x: 0.430, y: 0.315),
        CGPoint(x: 0.765, y: 0.690),
    ]

    public static let chipHeight: CGFloat = 30
    public static let codeCollapseLineCount = 20

    public static let calloutRuleWidth: CGFloat = 3
    public static let calloutInsetX: CGFloat = 16
    public static let calloutIconInsetX: CGFloat = 34
    public static let calloutInsetY: CGFloat = 8
    public static let calloutCornerRadius: CGFloat = 8
    public static let quoteRuleWidth: CGFloat = 2

    public static let tableRowPadding: CGFloat = 6
    public static let tableColumnGap: CGFloat = 18
    public static let tableRuleWidth: CGFloat = 1

    public static let imageCornerRadius: CGFloat = 8
    public static let imageShadowRadius: CGFloat = 10
    public static let imageCaptionGap: CGFloat = 8

    public static let thematicBreakSpace: CGFloat = 26

    public static func indentUnit(bodySize: CGFloat) -> CGFloat {
        (bodySize * 1.45).rounded()
    }

    public static func snap(
        _ value: CGFloat, grid: CGFloat, rounding: FloatingPointRoundingRule = .up
    ) -> CGFloat {
        guard grid > 0.5 else { return value.rounded() }
        return (value / grid).rounded(rounding) * grid
    }
}
