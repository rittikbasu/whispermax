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

private let wordPattern = try! NSRegularExpression(pattern: #"[\p{L}\p{M}\p{N}]+(?:['’\-][\p{L}\p{M}\p{N}]+)*"#)

public func correction(from pasted: String, to edited: String) -> Correction? {
    func words(in text: String) -> [(key: String, range: Range<String.Index>)] {
        wordPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            return (String(text[range].filter { $0.isLetter || $0.isNumber }), range)
        }
    }

    let old = words(in: pasted), new = words(in: edited)
    var i = 0, j = 0, hasNeighbour = false
    var result: Correction?
    func phrase(_ text: String, _ ranges: [Range<String.Index>]) -> String {
        text[ranges.first!.lowerBound..<ranges.last!.upperBound].split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    while i < old.count || j < new.count {
        if i < old.count, j < new.count, old[i].key == new[j].key {
            i += 1; j += 1; hasNeighbour = true
            continue
        }
        guard i < old.count, j < new.count else { return nil }
        var end: (Int, Int)?
        for a in (i + 1)...min(i + 3, old.count) {
            for b in (j + 1)...min(j + 3, new.count) {
                guard (a == old.count && b == new.count)
                    || (a < old.count && b < new.count && old[a].key == new[b].key),
                    !old[i..<a].contains(where: { word in new[j..<b].contains { $0.key == word.key } })
                else { continue }
                guard end == nil else { return nil }
                end = (a, b)
            }
        }
        guard let (a, b) = end else { return nil }
        let heard = phrase(pasted, old[i..<a].map(\.range))
        let preferred = phrase(edited, new[j..<b].map(\.range))
        defer { i = a; j = b }
        if similarityKey(heard) == similarityKey(preferred) { continue }
        guard correctionsSoundSimilar(heard, preferred) else { return nil }
        if a - i != b - j {
            let ranges = a - i > b - j ? old[i..<a].map(\.range) : new[j..<b].map(\.range)
            let (text, other) = a - i > b - j ? (pasted, preferred) : (edited, heard)
            for cut in 1..<ranges.count {
                if correctionsSoundSimilar(phrase(text, Array(ranges.prefix(cut))), other)
                    || correctionsSoundSimilar(phrase(text, Array(ranges.suffix(cut))), other) { return nil }
            }
        }
        let pair = Correction(heard: heard, preferred: preferred)
        if let result, !result.matches(pair) { return nil }
        result = pair
    }
    return hasNeighbour ? result : nil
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
        public let pair: Correction
        fileprivate let entryID: UUID
        fileprivate let createdEntry: Bool
        fileprivate let previousLearnedAt: Date?
    }

    private var pending: [Evidence] = []
    private var blocked: [Correction] = []

    public init() {}

    public mutating func discardExpired(at date: Date) {
        pending.removeAll { date.timeIntervalSince($0.firstSeen) >= 30 * 24 * 60 * 60 }
    }

    public mutating func observe(
        _ pair: Correction, dictation: UUID, at date: Date, isRealWord: (String) -> Bool,
        dictionary: inout [WordDictionaryEntry]
    ) -> Learned? {
        discardExpired(at: date)
        guard !blocked.contains(where: { $0.matches(pair) }),
              !dictionary.contains(where: { entry in
                  entry.heardAs?.contains { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                      .caseInsensitiveCompare(pair.heard) == .orderedSame } == true
              }) else { return nil }

        let oldWords = wordPattern.matches(in: pair.heard, range: NSRange(pair.heard.startIndex..., in: pair.heard))
        if oldWords.allSatisfy({ isRealWord((pair.heard as NSString).substring(with: $0.range)) }) {
            if let evidence = pending.first(where: { $0.pair.matches(pair) }) {
                guard evidence.dictation != dictation else { return nil }
            } else {
                pending.append(Evidence(pair: pair, dictation: dictation, firstSeen: date))
                return nil
            }
        }
        pending.removeAll { $0.pair.matches(pair) }

        if let index = dictionary.firstIndex(where: { $0.text.caseInsensitiveCompare(pair.preferred) == .orderedSame }) {
            let entry = dictionary[index]
            dictionary[index] = WordDictionaryEntry(
                id: entry.id, text: entry.text, createdAt: entry.createdAt,
                heardAs: (entry.heardAs ?? []) + [pair.heard], learnedAt: date
            )
            return Learned(pair: pair, entryID: entry.id, createdEntry: false, previousLearnedAt: entry.learnedAt)
        }
        let id = UUID()
        dictionary.append(WordDictionaryEntry(id: id, text: pair.preferred, createdAt: date, heardAs: [pair.heard], learnedAt: date))
        return Learned(pair: pair, entryID: id, createdEntry: true, previousLearnedAt: nil)
    }

    public mutating func undo(_ learned: Learned, dictionary: inout [WordDictionaryEntry]) {
        if !blocked.contains(where: { $0.matches(learned.pair) }) { blocked.append(learned.pair) }
        guard let index = dictionary.firstIndex(where: { $0.id == learned.entryID }) else { return }
        let entry = dictionary[index]
        let forms = (entry.heardAs ?? []).filter { $0.caseInsensitiveCompare(learned.pair.heard) != .orderedSame }
        if learned.createdEntry, forms.isEmpty, entry.text == learned.pair.preferred {
            dictionary.remove(at: index)
        } else {
            dictionary[index] = WordDictionaryEntry(
                id: entry.id, text: entry.text, createdAt: entry.createdAt,
                heardAs: forms, learnedAt: learned.previousLearnedAt
            )
        }
    }
}
