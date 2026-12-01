import Foundation

/// Replaces words the speech model was unsure of with a dictionary term that sounds the same,
/// for misspellings too far from the term for the spelling-based rescorer ("Mathis" for "Mattis").
/// `original` is the speech model's text that `tokens` describe; `text` may already carry hint edits.
public func soundAlikeHints(
    _ text: String, original: String, tokens: [(text: String, confidence: Float)], terms: [String]
) -> (text: String, replaced: Int) {
    let originalWords = original.split(whereSeparator: \.isWhitespace)
    let timed = dictionaryTimedWords(tokens)
    guard !terms.isEmpty, timed.map(\.text) == originalWords.map(String.init) else { return (text, 0) }
    let words = text.split(whereSeparator: \.isWhitespace)
    let wordConfidences = timed.map { $0.confidences.min() ?? 1 }
    // Usually nothing changed before this pass; align only when the rescorer edited, and only short texts.
    guard text == original || originalWords.count * words.count <= 250_000 else { return (text, 0) }
    let confidences = text == original ? wordConfidences : inheritedConfidences(originalWords, wordConfidences, words)
    let keyed = terms.map { ($0, soundKey($0)) }.filter { $0.1.count >= 3 }
    let lowercasedTerms = Set(terms.map { $0.lowercased() })

    func match(_ span: ArraySlice<Substring>) -> String? {
        guard (confidences[span.indices].min() ?? 1) < dictionaryHintConfidence else { return nil }
        let bodies = span.map { word -> String in
            var body = word.trimmingCharacters(in: .punctuationCharacters)
            if body.lowercased().hasSuffix("'s") || body.lowercased().hasSuffix("’s") { body.removeLast(2) }
            return body
        }
        // Two words can be one name ("Super base"), never across punctuation or with a short word.
        if span.count == 2 && (span.first!.last?.isPunctuation == true || span.last!.first?.isPunctuation == true
                               || bodies.contains { $0.count <= 3 }) { return nil }
        let joined = bodies.joined()
        if lowercasedTerms.contains(bodies.joined(separator: " ").lowercased()) || lowercasedTerms.contains(joined.lowercased()) { return nil }
        // Real words that sound like a name ("space", "vessel") stay; so do spellings far from the name.
        if bodies.allSatisfy(isEnglishWord) { return nil }
        let key = soundKey(joined)
        if span.count == 2 && key.count < 4 { return nil }
        let matches = keyed.filter { $0.1 == key }
        guard matches.count == 1, spellingDistance(joined.lowercased(), matches[0].0.lowercased()) <= 0.5 else { return nil }
        return matches[0].0
    }

    var output = ""
    var cursor = text.startIndex
    var replaced = 0
    var i = 0
    while i < words.count {
        let candidates = [2, 1].filter { i + $0 <= words.count }
        guard let (length, term) = candidates.lazy.compactMap({ n in match(words[i..<(i + n)]).map { (n, $0) } }).first else {
            i += 1
            continue
        }
        let start = words[i].startIndex, end = words[i + length - 1].endIndex
        let sentenceStart = startsSentence(text, at: start, after: i > 0 ? words[i - 1] : nil)
        if let replacement = formatDictionaryHint(text[start..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ")[...],
                                                  as: term, sentenceStart: sentenceStart) {
            output += text[cursor..<start] + replacement
            cursor = end
            replaced += 1
        }
        i += length
    }
    output += text[cursor...]
    return (output, replaced)
}

/// A rough sound key: voicing pairs merge, vowels drop (a leading vowel becomes "A"), silent h/w/y drop,
/// an r between a vowel and a consonant drops, and repeats collapse. "Mathis" and "Mattis" share "MTS".
func soundKey(_ raw: String) -> String {
    let s = Array(raw.lowercased().filter { $0.isLetter && $0.isASCII })
    func vowel(_ i: Int) -> Bool { s.indices.contains(i) && "aeiou".contains(s[i]) }
    func next(_ i: Int) -> Character? { s.indices.contains(i + 1) ? s[i + 1] : nil }
    var key: [Character] = []
    var i = 0
    while i < s.count {
        var sound: Character?
        var step = 1
        switch s[i] {
        case "a", "e", "i", "o", "u": sound = i == 0 ? "A" : nil
        case "p" where next(i) == "h": sound = "F"; step = 2
        case "p", "b": sound = "P"
        case "t" where next(i) == "h": sound = "T"; step = 2
        case "t", "d": sound = "T"
        case "c" where next(i) == "h", "s" where next(i) == "h": sound = "X"; step = 2
        case "c": sound = next(i).map { "eiy".contains($0) } == true ? "S" : "K"
        case "k", "q", "g", "j": sound = "K"
        case "x": key.append("K"); sound = "S"
        case "s", "z": sound = "S"
        case "f", "v": sound = "F"
        case "r": sound = vowel(i - 1) && !vowel(i + 1) ? nil : "R"
        case "h", "w", "y": sound = i == 0 && vowel(i + 1) ? Character(s[i].uppercased()) : nil
        default: sound = Character(s[i].uppercased())
        }
        if let sound, key.last != sound { key.append(sound) }
        i += step
    }
    return String(key)
}

// Words the hint pass changed keep no confidence of their own, so they count as certain.
private func inheritedConfidences(_ original: [Substring], _ confidences: [Float], _ text: [Substring]) -> [Float] {
    let n = original.count, m = text.count
    var common = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
    for i in stride(from: n - 1, through: 0, by: -1) {
        for j in stride(from: m - 1, through: 0, by: -1) {
            common[i][j] = original[i] == text[j] ? common[i + 1][j + 1] + 1 : max(common[i + 1][j], common[i][j + 1])
        }
    }
    var result = Array(repeating: Float(1), count: m)
    var i = 0, j = 0
    while i < n && j < m {
        if original[i] == text[j] {
            result[j] = confidences[i]
            i += 1
            j += 1
        } else if common[i + 1][j] >= common[i][j + 1] { i += 1 } else { j += 1 }
    }
    return result
}

private func spellingDistance(_ a: String, _ b: String) -> Double {
    let x = Array(a.filter(\.isLetter)), y = Array(b.filter(\.isLetter))
    guard !x.isEmpty, !y.isEmpty else { return 1 }
    var row = Array(0...y.count)
    for i in 1...x.count {
        var diagonal = row[0]
        row[0] = i
        for j in 1...y.count {
            let above = row[j]
            row[j] = min(row[j] + 1, row[j - 1] + 1, diagonal + (x[i - 1] == y[j - 1] ? 0 : 1))
            diagonal = above
        }
    }
    return Double(row[y.count]) / Double(max(x.count, y.count))
}
