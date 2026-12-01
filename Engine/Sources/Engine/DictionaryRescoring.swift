import Foundation

/// Hints only touch words the speech model scored below this; it is rarely wrong above it.
public let dictionaryHintConfidence: Float = 0.9

public struct DictionaryHintEdit: Hashable, Sendable {
    let original: [Substring]
    let replacement: [Substring]

    public init(original: String, replacement: String) {
        self.original = original.split(whereSeparator: \.isWhitespace)
        self.replacement = replacement.split(whereSeparator: \.isWhitespace)
    }
}

public func gateDictionaryHints(
    original: String, rescored: String, edits: [DictionaryHintEdit], tokens: [(text: String, confidence: Float)]
) -> (text: String, accepted: Int, rejected: Int) {
    guard !edits.isEmpty else { return (original, 0, 0) }
    let words = original.split(whereSeparator: \.isWhitespace)
    let timedWords = dictionaryTimedWords(tokens)
    guard timedWords.map(\.text) == words.map(String.init),
          let spans = alignDictionaryHints(words, to: rescored.split(whereSeparator: \.isWhitespace), edits: edits) else {
        return (original, 0, edits.count)
    }
    var output = ""
    var cursor = original.startIndex
    var accepted = 0
    for (span, edit) in spans {
        let confidences = timedWords[span].flatMap(\.confidences)
        guard let minimum = confidences.min(), minimum < dictionaryHintConfidence,
              confidences.allSatisfy({ (0...1).contains($0) }) else { continue }

        let span = absorbingSpelledNeighbours(span, of: words, into: edit.replacement, after: cursor,
                                              before: spans.first { $0.0.lowerBound >= span.upperBound }?.0.lowerBound)
        let start = words[span.lowerBound].startIndex
        let end = words[span.upperBound - 1].endIndex
        let sentenceStart = startsSentence(original, at: start, after: span.lowerBound > 0 ? words[span.lowerBound - 1] : nil)
        guard let replacement = formatDictionaryHint(original[start..<end], as: edit.replacement.joined(separator: " "),
                                                     sentenceStart: sentenceStart) else { continue }
        output += original[cursor..<start] + replacement
        cursor = end
        accepted += 1
    }
    output += original[cursor...]
    return (output, accepted, edits.count - accepted)
}

/// The rescorer can swap only part of a spoken name ("CLI proxy API" -> "CLI CLIProxyAPI").
/// Take in a neighbouring word when the name spells it out, so it isn't left behind.
func absorbingSpelledNeighbours(
    _ span: Range<Int>, of words: [Substring], into replacement: [Substring], after cursor: String.Index, before limit: Int?
) -> Range<Int> {
    func letters<S: Sequence>(_ text: S) -> String where S.Element == Character {
        String(text.filter { $0.isLetter || $0.isNumber }).lowercased()
    }
    func endsInLetter(_ word: Substring) -> Bool { word.last.map { $0.isLetter || $0.isNumber } ?? false }
    let name = letters(replacement.joined())
    var span = span
    var spoken = letters(words[span].joined())
    let previous = span.lowerBound - 1
    if previous >= 0, words[previous].startIndex >= cursor, endsInLetter(words[previous]),
       !letters(words[previous]).isEmpty, name == letters(words[previous]) + spoken {
        span = previous..<span.upperBound
        spoken = name
    }
    let next = span.upperBound
    if next < words.count, next < (limit ?? words.count), endsInLetter(words[next - 1]),
       !letters(words[next]).isEmpty, name == spoken + letters(words[next]) {
        span = span.lowerBound..<next + 1
    }
    return span
}

func dictionaryTimedWords(_ tokens: [(text: String, confidence: Float)]) -> [(text: String, confidences: [Float])] {
    var words: [(text: String, confidences: [Float])] = []
    var text = ""
    var confidences: [Float] = []
    func flush() {
        let word = text.trimmingCharacters(in: .whitespaces)
        if !word.isEmpty { words.append((word, confidences)) }
        text = ""
        confidences = []
    }
    for token in tokens where !token.text.isEmpty && token.text != "<blank>" && token.text != "<pad>" {
        if token.text.hasPrefix(" ") || token.text.hasPrefix("▁") {
            flush()
            text = String(token.text.dropFirst())
        } else {
            text += token.text
        }
        if token.text.contains(where: { $0.isLetter || $0.isNumber }) { confidences.append(token.confidence) }
    }
    flush()
    return words
}

private func alignDictionaryHints(
    _ original: [Substring], to rescored: [Substring], edits: [DictionaryHintEdit]
) -> [(Range<Int>, DictionaryHintEdit)]? {
    // The rescorer reports phrases without offsets, in confidence order. Use
    // both transcripts and reject ambiguous placements before reading confidence.
    guard edits.allSatisfy({ !$0.original.isEmpty && !$0.replacement.isEmpty }) else { return nil }
    let byFirstWord = Dictionary(grouping: Set(edits), by: { $0.original[0] })
    var remaining = Dictionary(edits.map { ($0, 1) }, uniquingKeysWith: +)
    var path: [(Range<Int>, DictionaryHintEdit)] = []
    var solution: [(Range<Int>, DictionaryHintEdit)]?
    var ambiguous = false
    var branches = 0

    func matches(_ phrase: [Substring], _ words: [Substring], at start: Int) -> Bool {
        let end = start + phrase.count
        return end <= words.count && words[start..<end].elementsEqual(phrase)
    }
    func search(_ start: Int, _ outputStart: Int) {
        var i = start, j = outputStart
        while !ambiguous, !Task.isCancelled {
            if i == original.count, j == rescored.count {
                if path.count == edits.count {
                    if solution == nil { solution = path } else { ambiguous = true }
                }
                return
            }
            for edit in i < original.count ? byFirstWord[original[i], default: []] : [] {
                guard remaining[edit, default: 0] > 0, matches(edit.original, original, at: i),
                      matches(edit.replacement, rescored, at: j) else { continue }
                branches += 1
                // A transcript with too many indistinguishable edits is unsafe to align.
                guard branches <= 1_000 else { ambiguous = true; return }
                let end = i + edit.original.count
                remaining[edit, default: 0] -= 1
                path.append((i..<end, edit))
                search(end, j + edit.replacement.count)
                path.removeLast()
                remaining[edit, default: 0] += 1
            }
            guard i < original.count, j < rescored.count, original[i] == rescored[j] else { return }
            i += 1
            j += 1
        }
    }
    search(0, 0)
    return ambiguous || Task.isCancelled ? nil : solution
}

func startsSentence(_ text: String, at start: String.Index, after previous: Substring?) -> Bool {
    guard let previous else { return true }
    let last = previous.reversed().drop(while: { "\"'”’)]}".contains($0) }).first
    return last.map { ".!?".contains($0) } == true || text[previous.endIndex..<start].contains(where: \.isNewline)
}

func formatDictionaryHint(_ original: Substring, as replacement: String, sentenceStart: Bool) -> String? {
    func endsInPossessive(_ text: Substring) -> Bool {
        let suffix = text.suffix(2).lowercased()
        return suffix == "'s" || suffix == "’s"
    }
    func parts(_ text: Substring) -> (prefix: Substring, core: Substring, possessive: Substring, suffix: Substring) {
        let prefix = text.prefix(while: \.isPunctuation)
        let rest = text.dropFirst(prefix.count)
        let suffix = rest.reversed().prefix(while: \.isPunctuation)
        let body = rest.dropLast(suffix.count)
        let possessive = endsInPossessive(body) ? body.suffix(2) : ""
        return (prefix, body.dropLast(possessive.count), possessive, rest.suffix(suffix.count))
    }
    let before = parts(original)
    let after = parts(replacement[...])
    // "that's" is a contraction, not a possessive; a name never stands in for it.
    if ["that", "let", "it", "he", "she", "what", "there", "here", "who", "where", "how"]
        .contains(before.core.lowercased()) && !before.possessive.isEmpty { return nil }
    // A span can cross punctuation or another possessive. Leave it alone if
    // there's no matching punctuation inside the replacement.
    let punctuation = before.core.filter(\.isPunctuation)
    if !punctuation.isEmpty {
        guard punctuation == after.core.filter(\.isPunctuation),
              before.core.split(whereSeparator: \.isWhitespace).filter({ !parts($0).possessive.isEmpty }).count
                <= after.core.split(whereSeparator: \.isWhitespace).filter({ !parts($0).possessive.isEmpty }).count else { return nil }
    }
    let prefix = before.prefix.isEmpty ? after.prefix : before.prefix
    let suffix = before.suffix.isEmpty ? after.suffix : before.suffix
    let possessive = before.possessive.isEmpty ? after.possessive : before.possessive
    var word = String(after.core)
    // Only a plain lowercase name gains a capital; "iPhone" keeps its own casing.
    if sentenceStart, before.core.first(where: \.isLetter)?.isUppercase == true, !word.contains(where: \.isUppercase),
       let initial = word.firstIndex(where: \.isLetter), word[initial].isLowercase {
        word.replaceSubrange(initial...initial, with: word[initial].uppercased())
    }
    return String(prefix) + word + possessive + suffix
}
