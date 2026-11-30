import Foundation

/// Semantic version comparison for core binary release checks (extracted from `AppState` to keep
/// version-parsing rules isolated and testable).
enum CoreVersionComparator {
    static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        func normalize(_ raw: String) -> (core: [Int], prerelease: [String])? {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if s.hasPrefix("v") { s.removeFirst() }
            if let plusIdx = s.firstIndex(of: "+") {
                s = String(s[..<plusIdx])
            }
            guard !s.isEmpty else { return nil }
            let parts = s.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            guard !parts[0].isEmpty else { return nil }
            let rawSegments = parts[0].split(separator: ".", omittingEmptySubsequences: false)
            guard !rawSegments.isEmpty else { return nil }
            var nums: [Int] = []
            nums.reserveCapacity(rawSegments.count)
            for seg in rawSegments {
                guard !seg.isEmpty,
                    seg.allSatisfy({ $0.isASCII && $0.isNumber }),
                    let val = Int(seg)
                else {
                    return nil
                }
                nums.append(val)
            }
            let pre =
                parts.count > 1 && !parts[1].isEmpty
                ? parts[1].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
                : []
            return (nums, pre)
        }
        guard let lhs = normalize(candidate) else {
            return false
        }
        guard let rhs = normalize(current) else {
            return true
        }
        let maxCount = max(lhs.core.count, rhs.core.count)
        for i in 0..<maxCount {
            let a = i < lhs.core.count ? lhs.core[i] : 0
            let b = i < rhs.core.count ? rhs.core[i] : 0
            if a != b { return a > b }
        }
        if lhs.prerelease.isEmpty && !rhs.prerelease.isEmpty { return true }
        if !lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        let preCount = min(lhs.prerelease.count, rhs.prerelease.count)
        for i in 0..<preCount {
            let lp = lhs.prerelease[i]
            let rp = rhs.prerelease[i]
            if lp == rp { continue }
            let lNum = UInt64(lp)
            let rNum = UInt64(rp)
            if let lNum, let rNum {
                return lNum > rNum
            }
            if lNum != nil { return false }
            if rNum != nil { return true }
            return lp > rp
        }
        return lhs.prerelease.count > rhs.prerelease.count
    }
}
