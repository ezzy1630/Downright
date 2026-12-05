import Foundation


enum FNV {
    static let offsetBasis: UInt64 = 0xcbf2_9ce4_8422_2325
    static let prime: UInt64 = 0x100_0000_01b3

    @inline(__always)
    static func combine(_ hash: UInt64, byte: UInt8) -> UInt64 {
        (hash ^ UInt64(byte)) &* prime
    }

    @inline(__always)
    static func combine(_ hash: UInt64, _ value: UInt64) -> UInt64 {
        var h = hash
        var v = value
        for _ in 0..<8 {
            h = combine(h, byte: UInt8(truncatingIfNeeded: v))
            v >>= 8
        }
        return h
    }

    static func combine(_ hash: UInt64, _ string: String) -> UInt64 {
        var h = hash
        for byte in string.utf8 { h = combine(h, byte: byte) }
        return h
    }

    static func hash(_ string: String) -> UInt64 {
        combine(offsetBasis, string)
    }

    @inline(__always)
    static func combine(_ hash: UInt64, utf16 units: UnsafePointer<unichar>, count: Int) -> UInt64 {
        var h = hash
        for i in 0..<count {
            let unit = units[i]
            h = combine(h, byte: UInt8(truncatingIfNeeded: unit))
            h = combine(h, byte: UInt8(unit >> 8))
        }
        return h
    }

    static func combine(_ hash: UInt64, _ text: NSString, range: NSRange) -> UInt64 {
        var h = hash
        var index = range.location
        let end = min(range.upperBound, text.length)
        withUnsafeTemporaryAllocation(of: unichar.self, capacity: 256) { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            while index < end {
                let chunk = Swift.min(256, end - index)
                text.getCharacters(baseAddress, range: NSRange(location: index, length: chunk))
                h = combine(h, utf16: baseAddress, count: chunk)
                index += chunk
            }
        }
        return h
    }

    static func hash(_ text: NSString, range: NSRange) -> UInt64 {
        combine(offsetBasis, text, range: range)
    }
}
