import Foundation

public struct PastedSpan {
    public let text: String
    private let left: String
    private let right: String

    public init?(text: String, in value: String, at location: Int) {
        let length = text.utf16.count
        guard !text.isEmpty, (0...value.utf16.count).contains(location),
              length <= value.utf16.count - location,
              let range = Range(NSRange(location: location, length: length), in: value),
              value[range] == text else { return nil }
        self.text = text
        left = String(value[..<range.lowerBound].suffix(30))
        right = String(value[range.upperBound...].prefix(30))
        guard edit(in: value) == text else { return nil }
    }

    public func edit(in value: String) -> String? {
        func uniqueRange(of anchor: String) -> Range<String.Index>? {
            guard let range = value.range(of: anchor),
                  value.range(of: anchor, range: value.index(after: range.lowerBound)..<value.endIndex) == nil
            else { return nil }
            return range
        }

        let start = left.count < 30
            ? (value.hasPrefix(left) ? value.index(value.startIndex, offsetBy: left.count) : nil)
            : uniqueRange(of: left)?.upperBound
        let end = right.count < 30
            ? (value.hasSuffix(right) ? value.index(value.endIndex, offsetBy: -right.count) : nil)
            : uniqueRange(of: right)?.lowerBound
        guard let start, let end, start < end else { return nil }
        return String(value[start..<end])
    }
}

public struct Correction: Codable, Equatable {
    public let heard: String
    public let preferred: String

    fileprivate func matches(_ other: Correction) -> Bool { sameHeardForm(heard, other.heard) && sameSpelling(preferred, other.preferred) }
}

public struct CorrectionCandidate: Equatable {
    public let pair: Correction
    fileprivate let isSimilar: Bool

    fileprivate init(heard: String, preferred: String) {
        pair = Correction(heard: heard, preferred: preferred)
        isSimilar = similarityKey(heard) == similarityKey(preferred) || correctionsSoundSimilar(heard, preferred)
    }
}
func wordRanges(_ text: String) -> [Range<String.Index>] {
    wordPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text) }
}

private func phrase(_ text: String, _ ranges: ArraySlice<Range<String.Index>>) -> String {
    collapseWhitespace(in: String(text[ranges.first!.lowerBound..<ranges.last!.upperBound]))
}

public func corrections(from pasted: String, to edited: String) -> [CorrectionCandidate] {
    correctionDiff(from: pasted, to: edited).candidates
}

public func correctionDiff(from pasted: String, to edited: String) -> (candidates: [CorrectionCandidate], changes: Int, tooMuch: Bool) {
    let old = wordRanges(pasted), new = wordRanges(edited)
    // Words retained by the shortest edit script form a longest common subsequence.
    let diff = new.map { String(edited[$0]) }.difference(from: old.map { String(pasted[$0]) })
    var removed = Set<Int>(), inserted = Set<Int>()
    for case .remove(let offset, _, _) in diff.removals { removed.insert(offset) }
    for case .insert(let offset, _, _) in diff.insertions { inserted.insert(offset) }
    let matches = Array(zip(old.indices.filter { !removed.contains($0) }, new.indices.filter { !inserted.contains($0) }))
    var i = 0, j = 0
    var groups: [(Range<Int>, Range<Int>)] = []
    for (a, b) in matches + [(old.count, new.count)] {
        if a > i || b > j { groups.append((i..<a, j..<b)) }
        i = a + 1
        j = b + 1
    }
    let replacements = groups.filter { !$0.0.isEmpty && !$0.1.isEmpty }
    let hunks = replacements.filter { $0.0.count <= 3 && $0.1.count <= 3 }
    guard replacements.reduce(0, { $0 + $1.0.count }) <= old.count / 2, hunks.count <= 3 else {
        return ([], groups.count, true)
    }
    var result: [CorrectionCandidate] = []
    for (before, after) in hunks {
        let heard = phrase(pasted, old[before]), preferred = phrase(edited, new[after])
        let candidate = CorrectionCandidate(heard: heard, preferred: preferred)
        if candidate.isSimilar, before.count != after.count, similarityKey(heard) != similarityKey(preferred) {
            let (text, ranges, other) = before.count > after.count ? (pasted, old[before], preferred) : (edited, new[after], heard)
            if (1..<ranges.count).contains(where: {
                correctionsSoundSimilar(phrase(text, ranges.prefix($0)), other)
                    || correctionsSoundSimilar(phrase(text, ranges.suffix($0)), other)
            }) { continue }
        }
        result.append(candidate)
    }
    let candidates = unambiguousCorrections(result)
    // Without a fix, losing most words is a rewrite too: a sent message can leave a placeholder sharing a word.
    let lost = groups.reduce(0) { $0 + $1.0.count }
    if !candidates.contains(where: \.isSimilar), hunks.count < replacements.count || lost > old.count / 2 {
        return ([], groups.count, true)
    }
    return (candidates, groups.count, false)
}

private func unambiguousCorrections(_ candidates: [CorrectionCandidate]) -> [CorrectionCandidate] {
    var result: [CorrectionCandidate] = [], conflicts = Set<String>()
    for candidate in candidates {
        let heard = candidate.pair.heard, preferred = candidate.pair.preferred
        if let existing = result.first(where: { sameHeardForm($0.pair.heard, heard) }) {
            if existing.pair.preferred != preferred { conflicts.insert(existing.pair.heard) }
            continue
        }
        result.append(candidate)
    }
    return result.filter { !conflicts.contains($0.pair.heard) }
}

private func splitCorrection(_ candidate: CorrectionCandidate, dictionary: [WordDictionaryEntry]) -> [CorrectionCandidate] {
    let heard = candidate.pair.heard, preferred = candidate.pair.preferred
    let old = wordRanges(heard), new = wordRanges(preferred)
    guard old.count > 1, new.count > 1, !dictionary.contains(where: { sameSpelling($0.text, preferred) }) else {
        return [candidate]
    }

    // Hunks have at most three words per side. Prefer existing terms over joins, and keep a
    // plausible whole name when the pieces have no such evidence or the alignment is tied.
    var best: [CorrectionCandidate]?
    var bestScore = (terms: 0, joins: candidate.isSimilar ? 0 : -1)
    func align(_ i: Int, _ j: Int, parts: [CorrectionCandidate], score: (terms: Int, joins: Int)) {
        for a in (i + 1)...old.count {
            for b in (j + 1)...new.count where (a == old.count) == (b == new.count) {
                if parts.isEmpty, a == old.count { continue }
                let from = phrase(heard, old[i..<a]), to = phrase(preferred, new[j..<b])
                guard from != to else { continue }
                let piece = CorrectionCandidate(heard: from, preferred: to)
                let existing = dictionary.first { sameSpelling($0.text, to) }
                guard piece.isSimilar || existing?.wasLearned == false else { continue }
                let joined = a - i > 1 && b - j == 1 && similarityKey(from) == similarityKey(to)
                let nextScore = (score.terms + (existing != nil ? 1 : 0), score.joins + (joined ? 1 : 0))
                let next = parts + [piece]
                if a < old.count {
                    align(a, b, parts: next, score: nextScore)
                } else if nextScore > bestScore {
                    best = next
                    bestScore = nextScore
                } else if nextScore == bestScore {
                    best = nil
                }
            }
        }
    }
    align(0, 0, parts: [], score: (0, 0))
    return best ?? [candidate]
}

private func similarityKey(_ form: String) -> String {
    String(form.lowercased().filter { $0.isLetter || $0.isNumber })
}

public func correctionsSoundSimilar(_ heard: String, _ preferred: String) -> Bool {
    let a = similarityKey(heard)
    let b = similarityKey(preferred)
    let longest = max(a.count, b.count)
    guard a != b, min(a.count, b.count) >= 2, longest <= 96 else { return false }

    func distance(_ a: String, _ b: String) -> Int {
        let lhs = Array(a), rhs = Array(b)
        var previous = Array(0...rhs.count)
        var previousPrevious = previous
        for i in lhs.indices {
            var row = [i + 1]
            for j in rhs.indices {
                let cost = lhs[i] == rhs[j] ? 0 : 1
                var best = min(previous[j + 1] + 1, row[j] + 1, previous[j] + cost)
                if i > 0, j > 0, lhs[i] == rhs[j - 1], lhs[i - 1] == rhs[j] {
                    best = min(best, previousPrevious[j - 1] + 1)
                }
                row.append(best)
            }
            previousPrevious = previous
            previous = row
        }
        return previous[rhs.count]
    }

    let spellingDistance = distance(a, b)
    if spellingDistance <= longest / 3 { return true }

    guard spellingDistance <= (longest + 1) / 2 else { return false }
    let lhs = soundKey(a), rhs = soundKey(b)
    let literalCount = min(lhs.literal.count, rhs.literal.count)
    if literalCount >= 2, lhs.literal.first == rhs.literal.first,
       distance(lhs.literal, rhs.literal) <= literalCount / 4 { return true }

    guard lhs.folded != lhs.literal || rhs.folded != rhs.literal else { return false }
    let consonants = min(lhs.folded.count, rhs.folded.count)
    let soundDistance = distance(lhs.folded, rhs.folded)
    if consonants >= 3, lhs.folded.first == rhs.folded.first, soundDistance <= consonants / 4 { return true }
    // A longer name may have two errors in the middle if both ends still match after folding.
    if consonants >= 6, soundDistance <= 2, lhs.folded.hasPrefix(String(rhs.folded.prefix(2))),
       lhs.folded.suffix(3) == rhs.folded.suffix(3) { return true }

    // A labial can also be heard at a dropped intervocalic h, but only with matching sounds on both sides.
    func matchesWeakH(_ sound: String, at offsets: [Int], with folded: String) -> Bool {
        guard sound.count == folded.count + 1 else { return false }
        return offsets.contains { offset in
            guard offset > 0, offset < folded.count else { return false }
            var key = folded
            key.insert("f", at: key.index(key.startIndex, offsetBy: offset))
            return sound == key
        }
    }
    return matchesWeakH(lhs.folded, at: rhs.weakH, with: rhs.folded)
        || matchesWeakH(rhs.folded, at: lhs.weakH, with: lhs.folded)
}

public struct CorrectionLearning: Codable, Equatable {
    public final class Learned {
        public var pairs: [Correction] { changes.map(\.pair) }
        fileprivate let changes: [(pair: Correction, id: UUID, previous: WordDictionaryEntry?)]
        fileprivate init(changes: [(Correction, UUID, WordDictionaryEntry?)]) { self.changes = changes }
    }

    public struct Counts {
        public enum Rejection: String { case notName, realWord, notSimilar, blocked, known, ownSpelling }
        public fileprivate(set) var healed = 0
        public fileprivate(set) var rejections: [Rejection: Int] = [:]
        public var rejected: Int { rejections.values.reduce(0, +) }
    }
    private var blocked: [Correction] = []
    public init() {}

    public mutating func observe(
        _ candidates: [CorrectionCandidate], at date: Date,
        dictionary: inout [WordDictionaryEntry], report: (Counts) -> Void = { _ in }
    ) -> Learned? {
        var counts = Counts()
        func reject(_ reason: Counts.Rejection) { counts.rejections[reason, default: 0] += 1 }
        let dictionaryWords = Set(dictionary.flatMap { entry in wordRanges(entry.text).map { entry.text[$0].lowercased() } })
        let split = unambiguousCorrections(candidates.flatMap { splitCorrection($0, dictionary: dictionary) })
        let changes: [(Correction, UUID, WordDictionaryEntry?)] = split.compactMap { candidate in
            let pair = candidate.pair, heard = pair.heard, preferred = pair.preferred
            // "Qlappt's" back to "Qlapt's" reverts the bare name.
            func base(_ text: String) -> String {
                ["'s", "’s"].contains(where: heard.hasSuffix) && ["'s", "’s"].contains(where: preferred.hasSuffix) ? String(text.dropLast(2)) : text
            }
            if let index = dictionary.firstIndex(where: { sameSpelling($0.text, base(heard)) }) {
                let term = dictionary[index].text, reverted = base(preferred)
                guard collapseWhitespace(in: term) != reverted else { reject(.ownSpelling); return nil }
                if dictionary[index].heardAs?.contains(where: { sameHeardForm($0, reverted) }) != true {
                    // Use the sound pass's eligibility and ambiguity rules to recognize a reversed swap.
                    let terms = dictionary.map { collapseWhitespace(in: $0.text) }.filter { !$0.isEmpty }
                    let swapped = replaceSoundAlikes(in: reverted, terms: terms, marking: replacementMark)
                    guard swapped != reverted,
                          sameSpelling(swapped.replacingOccurrences(of: String(replacementMark), with: ""), term)
                    else { reject(.ownSpelling); return nil }
                }
                setBlocked(true, heard: reverted, preferred: term)
                dictionary[index].heardAs?.removeAll { sameHeardForm($0, reverted) }
                if dictionary[index].wasLearned, dictionary[index].heardAs?.isEmpty == true { dictionary.remove(at: index) }
                counts.healed += 1
                return nil
            }
            let index = dictionary.firstIndex { sameSpelling($0.text, preferred) }
            let previous = index.map { dictionary[$0] }
            let userAdded = previous?.wasLearned == false
            guard candidate.isSimilar || userAdded else { reject(.notSimilar); return nil }
            let heardWords = wordRanges(heard).map { String(heard[$0]) }
            let ordinary = heardWords.allSatisfy {
                !isAllCaps($0) && !$0.dropFirst().contains(where: \.isUppercase)
                    && !$0.contains(where: \.isNumber) && (isEnglishWord($0) || dictionaryWords.contains($0.lowercased()))
            }
            // Joining real words into one name ("Rail One" -> "RailOne", "sun bloom" -> "sunbloom") is still safe.
            let joined = heardWords.count > 1 && !preferred.contains(where: \.isWhitespace)
                && similarityKey(heard) == similarityKey(preferred)
                && (preferred.dropFirst().contains(where: \.isUppercase) || !isEnglishWord(preferred))
            guard !ordinary || joined else { reject(.realWord); return nil }
            guard userAdded || wordRanges(preferred).contains(where: {
                let word = preferred[$0], lower = word.lowercased()
                return !calendarNames.contains(lower) && word.contains(where: \.isLetter)
                    && (word.contains(where: \.isUppercase) || !isEnglishWord(lower))
            }) else { reject(.notName); return nil }
            if previous == nil, includesDictionaryTerm(preferred, dictionary: dictionary) {
                reject(.notName); return nil
            }
            guard !isBlocked(heard: heard, preferred: preferred) else { reject(.blocked); return nil }
            guard !dictionary.contains(where: { $0.heardAs?.contains { sameHeardForm($0, heard) } == true })
            else { reject(.known); return nil }
            let entry = WordDictionaryEntry(id: previous?.id ?? UUID(), text: previous?.text ?? pair.preferred,
                createdAt: previous?.createdAt ?? date, heardAs: (previous?.heardAs ?? []) + [pair.heard],
                learnedAt: date, automaticallyAdded: previous?.wasLearned ?? true)
            if let index { dictionary[index] = entry } else { dictionary.append(entry) }
            return (pair, entry.id, previous)
        }
        report(counts)
        return changes.isEmpty ? nil : Learned(changes: changes)
    }

    public mutating func undo(_ learned: Learned, dictionary: inout [WordDictionaryEntry], block: Bool = true) {
        for (pair, id, previous) in learned.changes.reversed() {
            if block { setBlocked(true, heard: pair.heard, preferred: pair.preferred) }
            guard let index = dictionary.firstIndex(where: { $0.id == id }) else { continue }
            dictionary[index].heardAs?.removeAll { sameHeardForm($0, pair.heard) }
            if previous == nil, dictionary[index].wasLearned, dictionary[index].heardAs?.isEmpty != false, dictionary[index].text == pair.preferred {
                dictionary.remove(at: index)
            } else {
                if previous?.heardAs == nil, dictionary[index].heardAs?.isEmpty == true { dictionary[index].heardAs = nil }
                dictionary[index].learnedAt = previous?.learnedAt
                if dictionary[index].text == pair.preferred { dictionary[index].automaticallyAdded = previous?.automaticallyAdded }
            }
        }
    }

    public mutating func setBlocked(_ shouldBlock: Bool, heard: String, preferred: String) {
        let pair = Correction(heard: collapseWhitespace(in: heard), preferred: preferred)
        blocked.removeAll { $0.matches(pair) }
        if shouldBlock { blocked.append(pair) }
    }

    func isBlocked(heard: String, preferred: String) -> Bool {
        let pair = Correction(heard: heard, preferred: preferred)
        return blocked.contains { $0.matches(pair) }
    }
}

private func sameSpelling(_ a: String, _ b: String) -> Bool { collapseWhitespace(in: a).caseInsensitiveCompare(collapseWhitespace(in: b)) == .orderedSame }

private func includesDictionaryTerm(_ preferred: String, dictionary: [WordDictionaryEntry]) -> Bool {
    let words = wordRanges(preferred)
    guard words.count > 1 else { return false }
    return dictionary.contains { entry in
        let term = collapseWhitespace(in: entry.text)
        guard !term.isEmpty else { return false }
        var start = preferred.startIndex
        while let match = preferred.range(of: term, options: .caseInsensitive, range: start..<preferred.endIndex) {
            let covered = words.filter { $0.overlaps(match) }
            if !covered.isEmpty, covered.count < words.count,
               covered.allSatisfy({ match.lowerBound <= $0.lowerBound && $0.upperBound <= match.upperBound }) { return true }
            start = preferred.index(after: match.lowerBound)
        }
        return false
    }
}

private let calendarNames: Set<String> = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
    "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
