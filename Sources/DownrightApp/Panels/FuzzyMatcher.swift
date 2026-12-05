import AppKit

enum FuzzyMatcher {
    struct Match {
        var score: Int
        var positions: [Int]
    }

    private static let matchBase = 16
    private static let bonusBoundary = 10
    private static let bonusCamel = 8
    private static let bonusConsecutive = 8
    private static let bonusExactCase = 2
    private static let gapStart = -5
    private static let gapExtension = -1
    private static let leadingGapPenalty = -1
    private static let leadingGapFloor = -12
    private static let unreachable = Int.min / 4

    static func match(needle: String, in haystack: String) -> Match? {
        let needleChars = Array(needle)
        guard !needleChars.isEmpty else { return Match(score: 0, positions: []) }
        let hayChars = Array(haystack)
        guard needleChars.count <= hayChars.count else { return nil }

        let lowerNeedle = needleChars.map { Character($0.lowercased()) }
        let lowerHay = hayChars.map { Character($0.lowercased()) }
        guard isSubsequence(lowerNeedle, of: lowerHay) else { return nil }

        let n = lowerNeedle.count
        let m = lowerHay.count
        let bonuses = positionBonuses(lowerHay, hayChars)

        var score = [[Int]](repeating: [Int](repeating: unreachable, count: m), count: n)

        for j in 0..<m where lowerHay[j] == lowerNeedle[0] {
            let leading = max(leadingGapFloor, leadingGapPenalty * j)
            score[0][j] = matchBase + bonuses[j] * 2 + caseBonus(needleChars[0], hayChars[j]) + leading
        }

        for i in 1..<n {
            var bestGapped = unreachable
            for j in i..<m {
                if j > i {
                    let k = j - 2
                    let previous = score[i - 1][k]
                    if previous != unreachable {
                        bestGapped = max(bestGapped, previous - gapExtension * k)
                    }
                }
                guard lowerHay[j] == lowerNeedle[i] else { continue }
                var best = unreachable
                if score[i - 1][j - 1] != unreachable {
                    best = score[i - 1][j - 1] + bonusConsecutive
                }
                if bestGapped != unreachable {
                    best = max(best, bestGapped + gapStart + gapExtension * (j - 2))
                }
                guard best != unreachable else { continue }
                score[i][j] = best + matchBase + bonuses[j] + caseBonus(needleChars[i], hayChars[j])
            }
        }

        guard let last = (0..<m).filter({ score[n - 1][$0] != unreachable })
            .max(by: { score[n - 1][$0] < score[n - 1][$1] })
        else { return nil }

        var positions = [Int](repeating: 0, count: n)
        positions[n - 1] = last
        var j = last
        for i in stride(from: n - 1, to: 0, by: -1) {
            var bestK = i - 1
            var bestValue = unreachable
            for k in (i - 1)..<j where score[i - 1][k] != unreachable {
                let candidate = score[i - 1][k] + transition(gap: j - k - 1)
                if candidate > bestValue { bestValue = candidate; bestK = k }
            }
            positions[i - 1] = bestK
            j = bestK
        }

        return Match(score: score[n - 1][last], positions: positions)
    }

    static func highlighted(
        _ haystack: String,
        positions: [Int],
        base: [NSAttributedString.Key: Any],
        highlight: [NSAttributedString.Key: Any]
    ) -> NSAttributedString {
        let attributed = NSMutableAttributedString(string: haystack, attributes: base)
        guard !positions.isEmpty else { return attributed }

        var utf16Offset = 0
        var characterIndex = 0
        let wanted = Set(positions)
        for character in haystack {
            let width = String(character).utf16.count
            if wanted.contains(characterIndex) {
                attributed.addAttributes(highlight, range: NSRange(location: utf16Offset, length: width))
            }
            utf16Offset += width
            characterIndex += 1
        }
        return attributed
    }


    private static func transition(gap: Int) -> Int {
        gap == 0 ? bonusConsecutive : gapStart + gapExtension * (gap - 1)
    }

    private static func caseBonus(_ needle: Character, _ hay: Character) -> Int {
        needle == hay ? bonusExactCase : 0
    }

    private static func positionBonuses(_ lower: [Character], _ original: [Character]) -> [Int] {
        var bonuses = [Int](repeating: 0, count: lower.count)
        for j in 0..<lower.count {
            if j == 0 {
                bonuses[j] = bonusBoundary
            } else if isSeparator(original[j - 1]) {
                bonuses[j] = bonusBoundary
            } else if original[j - 1].isLowercase && original[j].isUppercase {
                bonuses[j] = bonusCamel
            }
        }
        return bonuses
    }

    private static func isSeparator(_ character: Character) -> Bool {
        character.isWhitespace || "-_/.,:;()[]{}<>#*`\"'".contains(character)
    }

    private static func isSubsequence(_ needle: [Character], of hay: [Character]) -> Bool {
        var index = 0
        for character in hay where character == needle[index] {
            index += 1
            if index == needle.count { return true }
        }
        return false
    }
}
