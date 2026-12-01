import Foundation

public struct WordDictionaryEntry: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let text: String
    public let createdAt: Date
    public var heardAs: [String]?
    public internal(set) var learnedAt: Date?
    var automaticallyAdded: Bool?
    var wasLearned: Bool { automaticallyAdded ?? (createdAt == learnedAt) }

    public init(id: UUID, text: String, createdAt: Date, heardAs: [String]? = nil, learnedAt: Date? = nil, automaticallyAdded: Bool? = nil) {
        self.id = id
        self.text = text
        self.createdAt = createdAt
        self.heardAs = heardAs
        self.learnedAt = learnedAt
        self.automaticallyAdded = automaticallyAdded
    }
}

public func recordCorrection(
    _ replacement: String, for selection: String, in dictionary: inout [WordDictionaryEntry], at date: Date
) {
    let word = collapseWhitespace(in: replacement)
    let variant = collapseWhitespace(in: selection)
    guard !word.isEmpty, !variant.isEmpty else { return }
    let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
    for index in dictionary.indices {
        dictionary[index].heardAs?.removeAll { collapseWhitespace(in: $0).compare(variant, options: .caseInsensitive) == .orderedSame }
    }
    let forms = variant.compare(word, options: .caseInsensitive) == .orderedSame ? [] : [variant]
    if let index = dictionary.firstIndex(where: { $0.text.compare(word, options: options) == .orderedSame }) {
        let entry = dictionary[index]
        dictionary[index] = WordDictionaryEntry(
            id: entry.id, text: word, createdAt: entry.createdAt,
            heardAs: (entry.heardAs ?? []) + forms, learnedAt: entry.learnedAt ?? date, automaticallyAdded: false
        )
    } else {
        dictionary.append(WordDictionaryEntry(id: UUID(), text: word, createdAt: date, heardAs: forms, learnedAt: date, automaticallyAdded: false))
    }
}

public func polish(_ text: String, dictionary: [WordDictionaryEntry]) -> String {
    let replaced = replaceVariants(in: text, dictionary: dictionary)
    let withoutCaptions = replaced.replacingOccurrences(
        of: #"\*[^*\n]{1,48}\*"#, with: " ", options: .regularExpression
    )
    var result = collapseWhitespace(in: withoutCaptions)

    // Learned names are fixed through their heard forms only, so "Mint" never recases "fresh mint".
    for term in dictionary.filter({ !$0.wasLearned }).map({ collapseWhitespace(in: $0.text) })
        .filter({ !$0.isEmpty }).sorted(by: { $0.count > $1.count }) {
        result = result.replacingOccurrences(
            of: wholeWordPattern(NSRegularExpression.escapedPattern(for: term)),
            with: NSRegularExpression.escapedTemplate(for: term),
            options: [.regularExpression, .caseInsensitive]
        )
    }
    return result
}

let wordPattern = try! NSRegularExpression(pattern: #"[\p{L}\p{M}\p{N}]+(?:['’\-][\p{L}\p{M}\p{N}]+)*"#)

public func adjustForInsertion(_ text: String, before: String?, after: String?, dictionary: [WordDictionaryEntry]) -> String {
    guard let before, let after, !text.isEmpty else { return text }
    let functionWords: Set<String> = [
        "a", "an", "the", "and", "but", "or", "so", "to", "of", "in", "on", "at", "for", "with",
        "as", "if", "it", "is", "that", "this", "then",
    ]
    var adjusted = text
    if let last = before.reversed().first(where: { !$0.isWhitespace || $0.isNewline }),
       !last.isNewline, !".!?".contains(last),
       let match = wordPattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
       let range = Range(match.range, in: text) {
        let word = text[range].lowercased()
        if functionWords.contains(word), !dictionary.contains(where: { $0.text.caseInsensitiveCompare(word) == .orderedSame }) {
            adjusted.replaceSubrange(range, with: word)
        }
    }
    if adjusted.last == ".", after.prefix(while: { !$0.isNewline }).contains(where: { !$0.isWhitespace }) {
        adjusted.removeLast()
    }
    if let next = after.first, next.isLetter || next.isNumber, let end = adjusted.last, !end.isWhitespace {
        adjusted.append(" ")
    }
    if let last = before.last, !adjusted.isEmpty,
       last.isLetter || last.unicodeScalars.allSatisfy(CharacterSet.decimalDigits.contains) || ".,!?;:)]}\"'”’".contains(last) {
        adjusted.insert(" ", at: adjusted.startIndex)
    }
    return adjusted
}

private func replaceVariants(in text: String, dictionary: [WordDictionaryEntry]) -> String {
    let variants = dictionary.flatMap { entry in
        (entry.heardAs ?? []).map { (phrase: collapseWhitespace(in: $0), term: entry.text) }
    }.filter { !$0.phrase.isEmpty }.sorted { $0.phrase.count > $1.phrase.count }
    guard !variants.isEmpty else { return text }

    let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
    var occupied = IndexSet()
    var replacements: [(range: NSRange, term: String)] = []

    for (phrase, term) in variants {
        let escaped = phrase.split(separator: " ")
            .map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: #"\s+"#)
        let expression = try! NSRegularExpression(
            pattern: "(?=(\(wholeWordPattern(escaped))))", options: .caseInsensitive
        )
        for match in expression.matches(in: text, range: fullRange) {
            let range = match.range(at: 1)
            let indices = range.lowerBound..<range.upperBound
            guard !occupied.intersects(integersIn: indices) else { continue }
            occupied.insert(integersIn: indices)
            replacements.append((range, term))
        }
    }

    let result = NSMutableString(string: text)
    for (range, term) in replacements.sorted(by: { $0.range.location > $1.range.location }) {
        result.replaceCharacters(in: range, with: term)
    }
    return result as String
}

private func wholeWordPattern(_ escaped: String) -> String {
    #"(?<![\p{L}\p{M}\p{N}])\#(escaped)(?![\p{L}\p{M}\p{N}])"#
}

func collapseWhitespace(in text: String) -> String {
    text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}
