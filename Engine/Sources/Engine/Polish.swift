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
        dictionary[index].heardAs?.removeAll { sameHeardForm($0, variant) }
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

public func polish(_ text: String, dictionary: [WordDictionaryEntry], learning: CorrectionLearning = .init()) -> String {
    // Captions go first, so a dictionary term that looks like one survives.
    let withoutCaptions = collapseWhitespace(in: collapseWhitespace(in: text).replacingOccurrences(
        of: #"\*[^*\n]{1,48}\*"#, with: " ", options: .regularExpression
    ))
    // Explicit heard-as fixes win; the words they produce are marked so no inferred fix reaches them.
    let replaced = replaceVariants(in: withoutCaptions, dictionary: dictionary, marking: replacementMark)
    let joined = joinSpelledWords(in: replaced, dictionary: dictionary)
    let terms = dictionary.map { (text: collapseWhitespace(in: $0.text), learned: $0.wasLearned) }.filter { !$0.text.isEmpty }
    var result = replaceSoundAlikes(in: joined, terms: terms.map(\.text), marking: replacementMark, learning: learning)

    // Learned names do not recase exact matches, so "Mint" never recases "fresh mint".
    for term in terms.filter({ !$0.learned }).map(\.text).sorted(by: { $0.count > $1.count }) {
        result = result.replacingOccurrences(
            of: wholeWordPattern(NSRegularExpression.escapedPattern(for: term)),
            with: NSRegularExpression.escapedTemplate(for: term),
            options: [.regularExpression, .caseInsensitive]
        )
    }
    // Drop the marks scalar by scalar; a mark can share a character with an accent that follows it.
    let mark = replacementMark.unicodeScalars.first!
    return collapseWhitespace(in: String(String.UnicodeScalarView(result.unicodeScalars.filter { $0 != mark })))
}

/// Brackets text a dictionary replacement wrote, for the length of one polish.
let replacementMark: Character = "\u{E000}"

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

private func replaceVariants(in text: String, dictionary: [WordDictionaryEntry], marking mark: Character) -> String {
    let variants = dictionary.flatMap { entry in
        // A number can come out as a word ("T three code"); match that too.
        let heard = entry.heardAs ?? []
        let spoken = ([entry.text] + heard).compactMap(distinctSpokenDigitsForm)
        return heard.map { (phrase: collapseWhitespace(in: $0), term: entry.text, exactCase: heardAsIsCaseSensitive($0)) }
            + spoken.map { (phrase: $0, term: entry.text, exactCase: false) }
    }.filter { !$0.phrase.isEmpty }.sorted { $0.phrase.count > $1.phrase.count }
    guard !variants.isEmpty else { return text }

    let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
    var occupied = IndexSet()
    var replacements: [(range: NSRange, term: String)] = []

    for (phrase, term, exactCase) in variants {
        let escaped = phrase.split(separator: " ")
            .map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: #"\s+"#)
        let expression = try! NSRegularExpression(
            pattern: "(?=(\(wholeWordPattern(escaped))))", options: exactCase ? [] : .caseInsensitive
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
        // Every word is marked, so no join reaches inside a fix either.
        result.replaceCharacters(in: range, with: term.split(separator: " ").map { "\(mark)\($0)\(mark)" }.joined(separator: " "))
    }
    return result as String
}

/// Two to four words that spell a one-word name between them become that name: "vex cloud" → "VexCloud".
/// Runs of plain English words are left alone, so a name like "Anyway" never swallows "any way".
func joinSpelledWords(in text: String, dictionary: [WordDictionaryEntry]) -> String {
    func key<S: StringProtocol>(_ text: S) -> String {
        String(String(text).precomposedStringWithCompatibilityMapping.lowercased().filter { $0.isLetter || $0.isNumber })
    }
    // Two names that spell the same letters are ambiguous; join neither.
    var names: [String: String?] = [:]
    for entry in dictionary {
        let name = collapseWhitespace(in: entry.text)
        let nameKey = key(name)
        guard !name.contains(" "), nameKey.count >= 4 else { continue }
        if let existing = names[nameKey] { if existing != name { names[nameKey] = .some(nil) } }
        else { names[nameKey] = name }
    }
    guard names.values.contains(where: { $0 != nil }) else { return text }

    func isLetterOrDigit(_ c: Character) -> Bool { c.isLetter || c.isNumber }
    func isEveryday(_ word: Substring) -> Bool {
        guard !word.contains(where: \.isNumber) else { return false }
        return word.count == 1 ? ["a", "i"].contains(word.lowercased()) : isEnglishWord(String(word))
    }
    let words = text.split(separator: " ", omittingEmptySubsequences: true)
    var output: [String] = []
    var index = 0
    while index < words.count {
        var joined = false
        for length in stride(from: 4, through: 2, by: -1) where index + length <= words.count {
            let span = Array(words[index..<index + length])
            guard !span.contains(where: { $0.unicodeScalars.contains(replacementMark.unicodeScalars.first!) }) else { continue }
            let first = span[0], last = span[length - 1]
            // Only the first word may open with a quote and only the last may close with punctuation or 's.
            let opening = first.prefix { !isLetterOrDigit($0) }
            var closing = String(last.reversed().prefix { !isLetterOrDigit($0) }.reversed())
            var lastCore = last.dropLast(closing.count)
            if let possessive = ["'s", "’s"].first(where: { lastCore.lowercased().hasSuffix($0) }) {
                lastCore = lastCore.dropLast(possessive.count)
                closing = possessive + closing
            }
            let cores = [first.dropFirst(opening.count)] + span.dropFirst().dropLast() + [lastCore]
            // Every piece is a plain run of letters and digits, so "drax/cloud" never loses its slash.
            guard cores.allSatisfy({ !$0.isEmpty && $0.allSatisfy(isLetterOrDigit) }),
                  let match = names[cores.map(key).joined()], let name = match,
                  !cores.allSatisfy(isEveryday) else { continue }
            output.append(opening + name + closing)
            index += length
            joined = true
            break
        }
        if !joined {
            output.append(String(words[index]))
            index += 1
        }
    }
    return output.joined(separator: " ")
}

private func wholeWordPattern(_ escaped: String) -> String {
    #"(?<![\p{L}\p{M}\p{N}\uE000])\#(escaped)(?![\p{L}\p{M}\p{N}\uE000])"#
}

func collapseWhitespace(in text: String) -> String {
    text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// The spoken form of a name with digits, only when it can't be everyday speech: "one password"
/// stays as said, while "T three code" has a lone letter no sentence would use.
func distinctSpokenDigitsForm(_ text: String) -> String? {
    guard let spoken = spokenDigitsForm(text) else { return nil }
    let distinct = spoken.split(separator: " ").contains { word in
        word.count == 1 ? !["a", "i"].contains(word.lowercased()) : !isEnglishWord(String(word))
    }
    return distinct ? spoken : nil
}
