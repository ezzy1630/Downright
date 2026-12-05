import Foundation


typealias Unit = UInt16

extension UInt16 {
    @inline(__always) static func of(_ scalar: Unicode.Scalar) -> Unit {
        Unit(scalar.value)
    }
}

@inline(__always) func isDigitUnit(_ u: Unit) -> Bool { u >= 0x30 && u <= 0x39 }

@inline(__always) func isLetterUnit(_ u: Unit) -> Bool {
    let lower = u | 0x20
    return lower >= 0x61 && lower <= 0x7A
}

@inline(__always) func isUpperUnit(_ u: Unit) -> Bool { u >= 0x41 && u <= 0x5A }

@inline(__always) func isHexDigitUnit(_ u: Unit) -> Bool {
    if isDigitUnit(u) { return true }
    let lower = u | 0x20
    return lower >= 0x61 && lower <= 0x66
}

@inline(__always) func isNewlineUnit(_ u: Unit) -> Bool { u == 0x0A || u == 0x0D }

@inline(__always) func isBlankUnit(_ u: Unit) -> Bool { u == 0x20 || u == 0x09 }

@inline(__always) func isSpaceUnit(_ u: Unit) -> Bool {
    u == 0x20 || (u >= 0x09 && u <= 0x0D)
}

@inline(__always) func isWordUnit(_ u: Unit) -> Bool {
    isLetterUnit(u) || isDigitUnit(u) || u == 0x5F || u >= 0x80
}

func asciiTable(_ characters: String) -> [Bool] {
    var table = [Bool](repeating: false, count: 128)
    for scalar in characters.unicodeScalars where scalar.value < 128 {
        table[Int(scalar.value)] = true
    }
    return table
}

@inline(__always) func member(_ u: Unit, _ table: [Bool]) -> Bool {
    u < 128 && table[Int(u)]
}


struct RunBuilder {
    private(set) var runs: [SyntaxRun] = []

    init(reservingFor unitCount: Int) {
        runs.reserveCapacity(max(8, unitCount / 6))
    }

    mutating func emit(_ token: SyntaxToken, _ range: Range<Int>) {
        guard range.lowerBound < range.upperBound else { return }
        if let last = runs.last, last.token == token, last.range.upperBound == range.lowerBound {
            runs[runs.count - 1].range.length += range.count
        } else {
            runs.append(SyntaxRun(range: NSRange(location: range.lowerBound, length: range.count), token: token))
        }
    }

    func finish() -> [SyntaxRun] { runs }
}
