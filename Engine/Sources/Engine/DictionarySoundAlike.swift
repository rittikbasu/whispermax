import Foundation

func replaceSoundAlikes(in text: String, terms: [String], marking mark: Character, learning: CorrectionLearning = .init()) -> String {
    guard !terms.isEmpty, !text.isEmpty else { return text }
    let spellings = Set(terms.map { $0.lowercased() })
    let markScalar = mark.unicodeScalars.first!
    let words = text.split(separator: " ")
    let bodies = words.map { word -> Substring? in
        guard !word.unicodeScalars.contains(markScalar) else { return nil }
        let core = soundParts(word).core
        return core.isEmpty ? nil : core
    }
    var eligible = bodies.map { core in
        guard let core else { return false }
        return !spellings.contains(core.lowercased()) && (isAllCaps(core) || !isEnglishWord(String(core)))
    }
    // A known two-word name can include a word we'd otherwise match on its own.
    for i in words.indices.dropLast() where eligible[i] || eligible[i + 1] {
        let span = text[words[i].startIndex..<words[i + 1].endIndex]
        if spellings.contains(soundParts(span).core.lowercased()) {
            eligible[i] = false
            eligible[i + 1] = false
        }
    }
    guard eligible.contains(true) else { return text }

    var uniqueTerms: [String: String] = [:]
    var seen = Set<String>()
    for term in terms {
        // Two consonants match too much ordinary text: "NOT" would become "Nate".
        let key = soundKey(term).folded
        guard key.count >= 3 else { continue }
        if seen.insert(key).inserted { uniqueTerms[key] = term }
        else { uniqueTerms[key] = nil }
    }
    guard !uniqueTerms.isEmpty else { return text }

    var output = ""
    var cursor = text.startIndex
    var i = 0
    while i < words.count {
        defer { i += 1 }
        guard eligible[i], let first = bodies[i] else { continue }
        let sentenceStart = i == 0 || words[i - 1].reversed().drop(while: { "\"'”’)]}".contains($0) })
            .first.map { ".!?".contains($0) } == true
        for length in [2, 1] where i + length <= words.count {
            let last = i + length - 1
            guard eligible[last], let second = bodies[last] else { continue }
            let body = length == 2 ? "\(first) \(second)" : String(first)
            let start = words[i].startIndex, end = words[last].endIndex
            guard let term = uniqueTerms[soundKey(body).folded], spellingDistance(body, term) <= 0.5,
                  !learning.isBlocked(heard: body, preferred: term),
                  let replacement = formatSoundAlike(text[start..<end], as: term,
                      sentenceStart: sentenceStart, marking: mark)
            else { continue }
            output += text[cursor..<start] + replacement
            cursor = end
            i = last
            break
        }
    }
    return cursor == text.startIndex ? text : output + text[cursor...]
}

private func soundParts(_ text: Substring) -> (prefix: Substring, core: Substring, possessive: Substring, suffix: Substring) {
    func isEdge(_ character: Character) -> Bool { !character.isLetter && !character.isNumber }
    let prefix = text.prefix(while: isEdge)
    let rest = text.dropFirst(prefix.count)
    let suffix = rest.reversed().prefix(while: isEdge)
    let body = rest.dropLast(suffix.count)
    let ending = body.suffix(2)
    let possessive = ["'s", "’s"].contains(ending.lowercased()) ? ending : ""
    return (prefix, body.dropLast(possessive.count), possessive, rest.suffix(suffix.count))
}

private func formatSoundAlike(_ original: Substring, as term: String, sentenceStart: Bool, marking mark: Character) -> String? {
    let before = soundParts(original), after = soundParts(term[...])
    func punctuation(_ core: Substring) -> String {
        core.filter { !$0.isLetter && !$0.isNumber && !$0.isWhitespace }
    }
    // Punctuation inside the span must survive the switch too.
    let inner = punctuation(before.core)
    guard inner.isEmpty || inner == punctuation(after.core) else { return nil }
    if !before.possessive.isEmpty,
       ["that", "let", "it", "he", "she", "what", "there", "here", "who", "where", "how"].contains(before.core.lowercased()) {
        return nil
    }
    var name = String(after.core)
    if sentenceStart, before.core.first?.isUppercase == true, !name.contains(where: \.isUppercase), let initial = name.first {
        name.replaceSubrange(...name.startIndex, with: initial.uppercased())
    }
    let prefix = before.prefix.isEmpty ? after.prefix : before.prefix
    let suffix = before.suffix.isEmpty ? after.suffix : before.suffix
    let possessive = before.possessive.isEmpty ? after.possessive : before.possessive
    let marked = name.split(separator: " ").map { "\(mark)\($0)\(mark)" }.joined(separator: " ")
    return prefix + marked + possessive + suffix
}

private func spellingDistance(_ a: String, _ b: String) -> Double {
    let x = Array(a.lowercased().filter(\.isLetter)), y = Array(b.lowercased().filter(\.isLetter))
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

/// Collapse similar consonants and repeats, keeping the literal sounds for learning's looser comparison.
func soundKey(_ raw: String) -> (literal: String, folded: String, weakH: [Int]) {
    let letters = Array(raw.lowercased().filter { $0.isLetter || $0.isNumber })
    var characters: [Character] = []
    var i = 0
    while i < letters.count {
        let letter = letters[i], next = i + 1 < letters.count ? letters[i + 1] : nil
        switch (letter, next) {
        case ("p", "h"): characters.append("f"); i += 1
        case ("q", "u"): characters.append(contentsOf: ["k", "w"]); i += 1
        case ("c", "k"): characters.append("k"); i += 1
        case ("c", "h"): characters.append(contentsOf: ["s", "h"]); i += 1
        case ("c", "e"), ("c", "i"), ("c", "y"): characters.append("s")
        case ("c", _), ("q", _): characters.append("k")
        case ("x", _): characters.append(contentsOf: ["k", "s"])
        case ("z", _): characters.append("s")
        default: characters.append(letter)
        }
        i += 1
    }
    let vowels = "aeiouy"
    var literal = "", folded = "", weakH: [Int] = []
    for (index, character) in characters.enumerated() where !vowels.contains(character) {
        if literal.last != character { literal.append(character) }
        if character == "h", index > 0 {
            let previous = characters[index - 1]
            if vowels.contains(previous), index + 1 < characters.count, vowels.contains(characters[index + 1]) {
                weakH.append(folded.count)
                continue
            }
            if previous.isLetter, !vowels.contains(previous) { continue }
        }
        let sound: Character = "vwf".contains(character) ? "f" : character
        if folded.last != sound { folded.append(sound) }
    }
    return (literal, folded, weakH)
}
