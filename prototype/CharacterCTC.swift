import Foundation

enum CharacterCTC {
    private static let characters = Array(" 'abcdefghijklmnopqrstuvwxyz")
    static let channels = characters.count + 1

    private struct Score {
        var blank = -Double.infinity
        var token = -Double.infinity
        var total: Double { CharacterCTC.logSum(blank, token) }
    }

    static func candidates(_ logits: [[Float]], width: Int) -> [String] {
        let tokens: [[Int]]
        if width == 1 {
            var previous = 0
            tokens = [logits.compactMap { scores in
                let best = scores.indices.max { scores[$0] < scores[$1] } ?? 0
                defer { previous = best }
                return best != 0 && best != previous ? best : nil
            }]
        } else {
            tokens = beam(logits, width: width)
        }
        var seen = Set<String>()
        return tokens.compactMap { indices in
            let draft = String(indices.map { characters[$0 - 1] }).trimmingCharacters(in: .whitespaces)
            let text = draft.contains(where: \.isLetter) ? draft : ""
            return seen.insert(text).inserted ? text : nil
        }
    }

    private static func beam(_ logits: [[Float]], width: Int) -> [[Int]] {
        var current = [([Int](), Score(blank: 0))]
        for scores in logits {
            // Subtracting any frame-wide constant preserves all candidate comparisons.
            let peak = scores.max() ?? 0
            let centered = scores.map { Double($0 - peak) }
            var next: [[Int]: Score] = [:]
            for (prefix, path) in current {
                let total = path.total
                let plain = next[prefix, default: Score()]
                next[prefix, default: Score()].blank = logSum(plain.blank, total + centered[0])
                for token in 1..<channels {
                    let emission = centered[token]
                    if token == prefix.last {
                        let existing = next[prefix, default: Score()].token
                        next[prefix, default: Score()].token = logSum(existing, path.token + emission)
                    }
                    let extensionScore = token == prefix.last ? path.blank : total
                    guard extensionScore.isFinite else { continue }
                    let extended = prefix + [token]
                    let existing = next[extended, default: Score()].token
                    next[extended, default: Score()].token = logSum(existing, extensionScore + emission)
                }
            }
            current = next.sorted {
                let left = $0.value.total
                let right = $1.value.total
                return left == right ? $0.key.lexicographicallyPrecedes($1.key) : left > right
            }.prefix(width).map { ($0.key, $0.value) }
        }
        return current.map(\.0)
    }

    private static func logSum(_ left: Double, _ right: Double) -> Double {
        let peak = max(left, right)
        guard peak.isFinite else { return peak }
        return peak + log1p(exp(min(left, right) - peak))
    }
}
