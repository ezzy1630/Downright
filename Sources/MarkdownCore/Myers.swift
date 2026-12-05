import Foundation


enum Myers {
    enum Step {
        case equal(oldIndex: Int, newIndex: Int)
        case delete(oldIndex: Int)
        case insert(newIndex: Int)
    }

    static func diff(
        _ old: [UInt64], _ new: [UInt64], maxDistance: Int = 4096
    ) -> [Step]? {
        let n = old.count, m = new.count
        if n == 0 { return (0..<m).map { .insert(newIndex: $0) } }
        if m == 0 { return (0..<n).map { .delete(oldIndex: $0) } }

        var prefix = 0
        while prefix < n, prefix < m, old[prefix] == new[prefix] { prefix += 1 }
        var hiOld = n, hiNew = m
        while hiOld > prefix, hiNew > prefix, old[hiOld - 1] == new[hiNew - 1] {
            hiOld -= 1
            hiNew -= 1
        }

        let smaller = Swift.min(n, m)
        let bailMinimumSide = 256
        let bailMargin = 4
        if smaller >= bailMinimumSide, n + m >= maxDistance - bailMargin {
            let small = n <= m ? old : new
            let large = n <= m ? new : old
            var present = Set<UInt64>()
            present.reserveCapacity(smaller)
            for hash in small { present.insert(hash) }
            let matchTarget = (n + m - maxDistance + 1) / 2
            var matched = 0
            for hash in large {
                if present.contains(hash) {
                    matched += 1
                    if matched >= matchTarget { break }
                }
            }
            if matched < matchTarget { return nil }
        }

        var steps: [Step] = []
        steps.reserveCapacity(n + m)
        if prefix > 0 {
            steps.append(contentsOf: (0..<prefix).map { .equal(oldIndex: $0, newIndex: $0) })
        }

        let midOld = hiOld - prefix
        let midNew = hiNew - prefix
        if midOld == 0 {
            steps.append(contentsOf: (prefix..<hiNew).map { .insert(newIndex: $0) })
        } else if midNew == 0 {
            steps.append(contentsOf: (prefix..<hiOld).map { .delete(oldIndex: $0) })
        } else if let middle = diffCore(
            old: Array(old[prefix..<hiOld]),
            new: Array(new[prefix..<hiNew]),
            base: prefix,
            maxDistance: maxDistance
        ) {
            steps.append(contentsOf: middle)
        } else {
            return nil
        }

        let suffixLength = n - hiOld
        for offset in 0..<suffixLength {
            steps.append(.equal(oldIndex: hiOld + offset, newIndex: hiNew + offset))
        }
        return steps
    }

    private static func diffCore(
        old: [UInt64], new: [UInt64], base: Int, maxDistance: Int
    ) -> [Step]? {
        let n = old.count, m = new.count

        let max = Swift.min(n + m, maxDistance)
        let offset = max
        var v = [Int](repeating: 0, count: 2 * max + 1)
        var trace: [[Int]] = []

        for d in 0...max {
            let used = offset - d
            trace.append(Array(v[used...used + 2 * d]))
            var k = -d
            while k <= d {
                defer { k += 2 }
                var x: Int
                if k == -d || (k != d && v[k - 1 + offset] < v[k + 1 + offset]) {
                    x = v[k + 1 + offset]
                } else {
                    x = v[k - 1 + offset] + 1
                }
                var y = x - k
                while x < n, y < m, old[x] == new[y] { x += 1; y += 1 }
                v[k + offset] = x
                if x >= n && y >= m {
                    return backtrack(trace: trace, d: d, n: n, m: m, base: base)
                }
            }
        }
        return nil
    }

    private static func backtrack(
        trace: [[Int]], d finalD: Int, n: Int, m: Int, base: Int
    ) -> [Step] {
        var steps: [Step] = []
        var x = n, y = m
        var d = finalD
        while d > 0 {
            let row = trace[d]
            let k = x - y
            let previousK: Int
            if k == -d || (k != d && row[k - 1 + d] < row[k + 1 + d]) {
                previousK = k + 1
            } else {
                previousK = k - 1
            }
            let previousX = row[previousK + d]
            let previousY = previousX - previousK

            while x > previousX, y > previousY {
                x -= 1; y -= 1
                steps.append(.equal(oldIndex: x + base, newIndex: y + base))
            }
            if x > previousX {
                x -= 1
                steps.append(.delete(oldIndex: x + base))
            } else if y > previousY {
                y -= 1
                steps.append(.insert(newIndex: y + base))
            }
            d -= 1
        }
        while x > 0, y > 0 {
            x -= 1; y -= 1
            steps.append(.equal(oldIndex: x + base, newIndex: y + base))
        }
        return steps.reversed()
    }
}
