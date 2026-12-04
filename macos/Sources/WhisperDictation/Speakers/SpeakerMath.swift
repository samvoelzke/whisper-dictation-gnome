import Accelerate
import Foundation

// Speaker clustering – a direct port of the GNOME speaker.py math (weighted average linkage on
// cosine similarity, adaptive threshold, folding of tiny clusters).

nonisolated enum SpeakerMath {
    static let thresholds: [Double] = [0.5, 0.55, 0.6, 0.65, 0.7, 0.75, 0.8]
    static let sameVoiceSim = 0.8
    static let maxClusterSegments = 1500
    static let minSpeakerSeconds = 8.0
    static let minSpeakerFraction = 0.03
    static let distinctSpeakerSeconds = 15.0
    static let distinctMaxSim = 0.3
    static let meThreshold = 0.7, meMargin = 0.05
    static let namedThreshold = 0.7, namedMargin = 0.05

    static func unit(_ v: [Double]) -> [Double]? {
        var n = 0.0
        vDSP_svesqD(v, 1, &n, vDSP_Length(v.count))
        n = n.squareRoot()
        guard n > 1e-9 else { return nil }
        return v.map { $0 / n }
    }

    static func dot(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == b.count else { return -1 }
        var r = 0.0
        vDSP_dotprD(a, 1, b, 1, &r, vDSP_Length(a.count))
        return r
    }

    struct Merge { let i: Int; let j: Int; let sim: Double }

    /// Weighted average linkage merge history (row-major first max ⇒ i < j).
    static func mergeHistory(_ x: [[Double]], weights: [Double]) -> [Merge] {
        let n = x.count
        guard n > 1 else { return [] }
        var s = [Double](repeating: 0, count: n * n)
        for i in 0..<n {
            for j in i..<n {
                let v = i == j ? -Double.infinity : dot(x[i], x[j])
                s[i * n + j] = v; s[j * n + i] = v
            }
        }
        var size = weights.map { $0 > 0 ? $0 : 1e-3 }
        var merges: [Merge] = []
        var row = [Double](repeating: 0, count: n)
        for _ in 0..<(n - 1) {
            var maxValue = 0.0
            var maxIndex: vDSP_Length = 0
            vDSP_maxviD(s, 1, &maxValue, &maxIndex, vDSP_Length(n * n))
            let i = Int(maxIndex) / n, j = Int(maxIndex) % n
            let (a, b) = (min(i, j), max(i, j))
            merges.append(Merge(i: a, j: b, sim: maxValue))
            let wa = size[a], wb = size[b], total = wa + wb
            for k in 0..<n {
                let va = s[a * n + k], vb = s[b * n + k]
                row[k] = (va == -.infinity || vb == -.infinity) ? -.infinity : (wa * va + wb * vb) / total
            }
            for k in 0..<n {
                s[a * n + k] = row[k]; s[k * n + a] = row[k]
                s[b * n + k] = -.infinity; s[k * n + b] = -.infinity
            }
            s[a * n + a] = -.infinity
            size[a] = total
        }
        return merges
    }

    /// Apply a prefix of the merges; ids in order of first appearance.
    static func cut(_ n: Int, merges: [Merge], count: Int) -> [Int] {
        var parent = Array(0..<n)
        func find(_ x: Int) -> Int {
            var x = x
            while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }
            return x
        }
        for m in merges.prefix(count) { parent[find(m.j)] = find(m.i) }
        var ids: [Int: Int] = [:]
        return (0..<n).map { k in
            let r = find(k)
            if let id = ids[r] { return id }
            let id = ids.count; ids[r] = id; return id
        }
    }

    static func cut(_ n: Int, merges: [Merge], threshold: Double) -> [Int] {
        cut(n, merges: merges, count: merges.prefix { $0.sim >= threshold }.count)
    }

    static func centroids(_ x: [[Double]], weights: [Double], labels: [Int]) -> [Int: [Double]] {
        var sums: [Int: [Double]] = [:]
        for (k, l) in labels.enumerated() {
            var acc = sums[l] ?? [Double](repeating: 0, count: x[k].count)
            for d in 0..<acc.count { acc[d] += weights[k] * x[k][d] }
            sums[l] = acc
        }
        return sums.compactMapValues { unit($0) }
    }

    static func renumber(_ labels: [Int]) -> [Int] {
        var ids: [Int: Int] = [:]
        return labels.map { l in
            if let id = ids[l] { return id }
            let id = ids.count; ids[l] = id; return id
        }
    }

    /// Fold clusters with little talk time into real speakers.
    static func foldSmall(_ x: [[Double]], weights: [Double], labels: [Int]) -> ([Int], [Int: [Double]]) {
        let c = centroids(x, weights: weights, labels: labels)
        var talk: [Int: Double] = [:]
        for (k, l) in labels.enumerated() { talk[l, default: 0] += weights[k] }
        let total = talk.values.reduce(0, +)
        let floor = max(minSpeakerSeconds, minSpeakerFraction * total)
        var big = Set(talk.filter { $0.value >= floor }.map(\.key))
        if big.isEmpty, let largest = talk.max(by: { $0.value < $1.value })?.key { big.insert(largest) }
        for (cluster, t) in talk.sorted(by: { $0.value > $1.value }) where !big.contains(cluster) && t >= distinctSpeakerSeconds {
            guard let cc = c[cluster] else { continue }
            if big.allSatisfy({ b in c[b].map { dot($0, cc) } ?? -1 < distinctMaxSim }) { big.insert(cluster) }
        }
        let bigList = big.sorted()
        var out = labels
        for (k, l) in labels.enumerated() where !big.contains(l) {
            out[k] = bigList.max { (c[$0].map { dot($0, x[k]) } ?? -2) < (c[$1].map { dot($0, x[k]) } ?? -2) } ?? l
        }
        out = renumber(out)
        return (out, centroids(x, weights: weights, labels: out))
    }

    /// Weighted centroid silhouette.
    static func separation(_ x: [[Double]], weights: [Double], labels: [Int], centroids c: [Int: [Double]]) -> Double {
        var num = 0.0, den = 0.0
        for (k, l) in labels.enumerated() {
            guard let own = c[l].map({ dot(x[k], $0) }) else { continue }
            let other = c.filter { $0.key != l }.map { dot(x[k], $0.value) }.max() ?? -1
            let sil = (own - other) / max(abs(own), abs(other), 1e-6)
            num += weights[k] * sil; den += weights[k]
        }
        return den > 0 ? num / den : 0
    }

    static func closestPair(_ c: [Int: [Double]]) -> Double {
        let vs = Array(c.values)
        var best = -1.0
        for a in 0..<vs.count { for b in (a + 1)..<vs.count where b < vs.count { best = max(best, dot(vs[a], vs[b])) } }
        return best
    }

    /// Cluster embedded segments. `k > 0` forces that many speakers.
    static func cluster(_ x: [[Double]], weights: [Double], k: Int) -> ([Int], [Int: [Double]]) {
        let n = x.count
        guard n > 1 else { return (Array(repeating: 0, count: n), n == 1 ? [0: x[0]] : [:]) }
        var anchors = Array(0..<n)
        if n > maxClusterSegments {
            anchors = Array(anchors.enumerated().sorted { weights[$0.element] > weights[$1.element] || (weights[$0.element] == weights[$1.element] && $0.offset < $1.offset) }
                .prefix(maxClusterSegments).map(\.element)).sorted()
        }
        let ax = anchors.map { x[$0] }, aw = anchors.map { weights[$0] }
        let merges = mergeHistory(ax, weights: aw)
        var labels: [Int]
        var cents: [Int: [Double]]
        if k > 0 {
            labels = cut(ax.count, merges: merges, count: ax.count - max(1, k))
            cents = centroids(ax, weights: aw, labels: labels)
        } else {
            var best = foldSmall(ax, weights: aw, labels: cut(ax.count, merges: merges, threshold: thresholds[0]))
            var bestScore = -Double.infinity
            for t in thresholds {
                let option = foldSmall(ax, weights: aw, labels: cut(ax.count, merges: merges, threshold: t))
                guard option.1.count >= 2, closestPair(option.1) < sameVoiceSim else { continue }
                let score = separation(ax, weights: aw, labels: option.0, centroids: option.1)
                if score > bestScore + 1e-6 { best = option; bestScore = score }
            }
            (labels, cents) = best
        }
        var full = [Int](repeating: -1, count: n)
        for (a, idx) in anchors.enumerated() { full[idx] = labels[a] }
        for idx in 0..<n where full[idx] < 0 {
            full[idx] = cents.max { dot($0.value, x[idx]) < dot($1.value, x[idx]) }?.key ?? 0
        }
        return (full, cents)
    }

    /// Best cluster for "Ich" given the profile references.
    static func pickMe(_ centroids: [Int: [Double]], refs: [[Double]]) -> Int? {
        guard !refs.isEmpty else { return nil }
        let scores = centroids.map { (id, c) in (id, refs.compactMap(unit).map { dot($0, c) }.max() ?? -1) }.sorted { $0.1 > $1.1 }
        guard let best = scores.first, best.1 >= meThreshold else { return nil }
        if scores.count == 1 || best.1 - scores[1].1 >= meMargin { return best.0 }
        return nil
    }

    /// Greedy one-to-one matching of clusters to known names.
    static func matchNames(_ centroids: [Int: [Double]], registry: [String: [[Double]]]) -> [Int: String] {
        var candidates: [(Int, String, Double)] = []
        for (id, c) in centroids {
            guard let uc = unit(c) else { continue }
            let scores = registry.map { name, refs in (name, refs.compactMap(unit).map { dot($0, uc) }.max() ?? -1) }.sorted { $0.1 > $1.1 }
            guard let top = scores.first else { continue }
            let runnerUp = scores.count > 1 ? scores[1].1 : -1
            if top.1 >= namedThreshold && top.1 - runnerUp >= namedMargin { candidates.append((id, top.0, top.1)) }
        }
        var used = Set<String>(), taken = Set<Int>(), out: [Int: String] = [:]
        for (id, name, _) in candidates.sorted(by: { $0.2 > $1.2 }) where !used.contains(name) && !taken.contains(id) {
            out[id] = name; used.insert(name); taken.insert(id)
        }
        return out
    }
}
