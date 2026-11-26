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

    fileprivate func matches(_ other: Correction) -> Bool {
        heard.caseInsensitiveCompare(other.heard) == .orderedSame
            && preferred.caseInsensitiveCompare(other.preferred) == .orderedSame
    }
}

public struct CorrectionCandidate: Equatable {
    public let pair: Correction
    public let widened: Correction?
}
private func wordRanges(_ text: String) -> [Range<String.Index>] {
    wordPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text) }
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
    func phrase(_ text: String, _ ranges: ArraySlice<Range<String.Index>>) -> String {
        collapseWhitespace(in: String(text[ranges.first!.lowerBound..<ranges.last!.upperBound]))
    }
    var result: [CorrectionCandidate] = [], conflicts = Set<String>()
    for (before, after) in hunks {
        let i = before.lowerBound, a = before.upperBound
        let heard = phrase(pasted, old[before]), preferred = phrase(edited, new[after])
        if similarityKey(heard) != similarityKey(preferred) {
            guard correctionsSoundSimilar(heard, preferred) else { continue }
            let (text, ranges, other) = before.count > after.count ? (pasted, old[before], preferred) : (edited, new[after], heard)
            if before.count != after.count, (1..<ranges.count).contains(where: {
                correctionsSoundSimilar(phrase(text, ranges.prefix($0)), other)
                    || correctionsSoundSimilar(phrase(text, ranges.suffix($0)), other)
            }) { continue }
        }
        if let existing = result.first(where: { $0.pair.heard.caseInsensitiveCompare(heard) == .orderedSame }) {
            if existing.pair.preferred != preferred { conflicts.insert(existing.pair.heard) }
            continue
        }
        let neighbour = pasted[old[a < old.count ? a : i - 1]]
        let widened: Correction? = if before.count != 1 || functionWords.contains(heard.lowercased())
            || functionWords.contains(neighbour.lowercased()) { nil }
            else if a < old.count { Correction(heard: "\(heard) \(neighbour)", preferred: "\(preferred) \(neighbour)") }
            else { Correction(heard: "\(neighbour) \(heard)", preferred: "\(neighbour) \(preferred)") }
        result.append(CorrectionCandidate(pair: Correction(heard: heard, preferred: preferred), widened: widened))
    }
    let candidates = result.filter { !conflicts.contains($0.pair.heard) }
    return (candidates, groups.count, candidates.isEmpty && hunks.count < replacements.count)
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

    func soundKey(_ text: String) -> String {
        var key = text
        for (old, new) in [("ph", "f"), ("qu", "kw"), ("ck", "k"), ("ch", "sh"), ("c", "k"), ("q", "k"), ("x", "ks"), ("z", "s")] {
            key = key.replacingOccurrences(of: old, with: new)
        }
        var result = ""
        for character in key where !"aeiouy".contains(character) {
            if result.last != character { result.append(character) }
        }
        return result
    }

    guard spellingDistance <= (longest + 1) / 2 else { return false }
    let lhs = soundKey(a), rhs = soundKey(b)
    let consonants = min(lhs.count, rhs.count)
    return consonants >= 2 && (lhs == rhs || (lhs.first == rhs.first && distance(lhs, rhs) <= consonants / 4))
}

public struct CorrectionLearning: Codable, Equatable {
    private struct Evidence: Codable, Equatable {
        let pair: Correction
        let dictation: UUID
        let firstSeen: Date
    }

    public struct Learned {
        public var pairs: [Correction] { changes.map(\.pair) }
        fileprivate let changes: [(pair: Correction, id: UUID, created: Bool, previousLearnedAt: Date?)]
    }

    public struct Counts {
        public enum Rejection: String { case notName, noContext, blocked, known, sameDictation }
        public fileprivate(set) var learned = 0
        public fileprivate(set) var pending = 0
        public fileprivate(set) var rejections: [Rejection: Int] = [:]
        public var rejected: Int { rejections.values.reduce(0, +) }
    }
    private var pending: [Evidence] = []
    private var blocked: [Correction] = []
    public init() {}

    public mutating func discardExpired(at date: Date) {
        pending.removeAll { date.timeIntervalSince($0.firstSeen) >= 30 * 24 * 60 * 60 }
    }

    public mutating func observe(
        _ candidates: [CorrectionCandidate], dictation: UUID, at date: Date, isKnown: (String) -> Bool,
        dictionary: inout [WordDictionaryEntry], report: (Counts) -> Void = { _ in }
    ) -> Learned? {
        discardExpired(at: date)
        var counts = Counts()
        func reject(_ reason: Counts.Rejection) { counts.rejections[reason, default: 0] += 1 }
        let dictionaryWords = Set(dictionary.flatMap { entry in wordRanges(entry.text).map { entry.text[$0].lowercased() } })
        let changes: [(Correction, UUID, Bool, Date?)] = candidates.compactMap { candidate in
            let heard = candidate.pair.heard, preferred = candidate.pair.preferred
            let words = wordRanges(heard).map { String(heard[$0]) }
            let ordinary = words.allSatisfy { isKnown($0) || isKnown($0.lowercased()) || dictionaryWords.contains($0.lowercased()) }
            // The spell checker also knows many names, so a capital is enough when what was heard is not a word.
            guard wordRanges(preferred).contains(where: {
                let word = preferred[$0], lower = word.lowercased()
                return !calendarNames.contains(lower) && (word.dropFirst().contains(where: \.isUppercase) || !isKnown(lower)
                    || !ordinary && word.first?.isUppercase == true)
            }) else { reject(.notName); return nil }
            guard let pair = ordinary && words.count == 1 ? candidate.widened : candidate.pair else { reject(.noContext); return nil }
            guard !blocked.contains(where: { $0.matches(pair) }) else { reject(.blocked); return nil }
            guard !dictionary.contains(where: {
                $0.heardAs?.contains { collapseWhitespace(in: $0).caseInsensitiveCompare(pair.heard) == .orderedSame } == true
            }) else { reject(.known); return nil }
            if ordinary {
                guard let evidence = pending.first(where: { $0.pair.matches(pair) }) else {
                    pending.append(Evidence(pair: pair, dictation: dictation, firstSeen: date))
                    counts.pending += 1
                    return nil
                }
                guard evidence.dictation != dictation else { reject(.sameDictation); return nil }
            }
            pending.removeAll { $0.pair.matches(pair) }
            let index = dictionary.firstIndex { $0.text.caseInsensitiveCompare(pair.preferred) == .orderedSame }
            let previous = index.map { dictionary[$0] }
            let entry = WordDictionaryEntry(id: previous?.id ?? UUID(), text: previous?.text ?? pair.preferred,
                createdAt: previous?.createdAt ?? date, heardAs: (previous?.heardAs ?? []) + [pair.heard], learnedAt: date)
            if let index { dictionary[index] = entry } else { dictionary.append(entry) }
            return (pair, entry.id, previous == nil, previous?.learnedAt)
        }
        counts.learned = changes.count
        report(counts)
        return changes.isEmpty ? nil : Learned(changes: changes)
    }

    public mutating func undo(_ learned: Learned, dictionary: inout [WordDictionaryEntry]) {
        for (pair, id, created, previousLearnedAt) in learned.changes.reversed() {
            setBlocked(true, heard: pair.heard, preferred: pair.preferred)
            guard let index = dictionary.firstIndex(where: { $0.id == id }) else { continue }
            dictionary[index].heardAs?.removeAll { $0.caseInsensitiveCompare(pair.heard) == .orderedSame }
            if created, dictionary[index].heardAs?.isEmpty != false, dictionary[index].text == pair.preferred {
                dictionary.remove(at: index)
            } else { dictionary[index].learnedAt = previousLearnedAt }
        }
    }

    public mutating func setBlocked(_ shouldBlock: Bool, heard: String, preferred: String) {
        let pair = Correction(heard: collapseWhitespace(in: heard), preferred: preferred)
        blocked.removeAll { $0.matches(pair) }
        if shouldBlock { blocked.append(pair) }
        pending.removeAll { $0.pair.matches(pair) }
    }
}

private let functionWords: Set<String> = [
    "a", "an", "the", "to", "of", "in", "on", "at", "for", "with", "as", "from", "by", "about", "into", "over", "under", "after", "before",
    "i", "me", "you", "he", "him", "she", "her", "it", "we", "us", "they", "them", "my", "your", "his", "its", "our", "their",
    "this", "that", "these", "those", "who", "which", "what", "am", "is", "are", "was", "were", "be", "been", "being",
    "have", "has", "had", "do", "does", "did", "can", "could", "will", "would", "shall", "should", "may", "might", "must",
    "and", "but", "or", "so", "if", "then", "than", "because", "while", "although", "whether", "unless", "nor",
]
private let calendarNames: Set<String> = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
    "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
