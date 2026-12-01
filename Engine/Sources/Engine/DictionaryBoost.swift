import Foundation

let englishWords: Set<Substring> = {
    guard let url = Bundle.module.url(forResource: "EnglishWords", withExtension: "txt"),
          let words = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    return Set(words.split(separator: "\n"))
}()

public func dictionaryBoostTerms(from dictionary: [WordDictionaryEntry]) -> [String] {
    let ranked = dictionary.sorted { ($0.learnedAt ?? $0.createdAt) > ($1.learnedAt ?? $1.createdAt) }
    var seen = Set<String>()
    var terms: [String] = []
    for entry in ranked {
        let term = collapseWhitespace(in: entry.text)
        guard term.lazy.filter(\.isLetter).prefix(3).count == 3 else { continue }
        let lower = term.lowercased()
        let words = lower.split(separator: " ")
        // A plain English word stays out even if it is capitalized. Phrases may
        // be names: only skip phrases written entirely in ordinary lowercase words.
        if (words.count == 1 || term == lower), words.allSatisfy(englishWords.contains) { continue }
        guard seen.insert(lower).inserted else { continue }
        terms.append(term)
        if terms.count == 200 { break }
    }
    return terms
}

/// An ordinary English word, allowing for simple endings the list doesn't carry ("makes", "spaced").
func isEnglishWord(_ word: String) -> Bool {
    let word = word.lowercased()
    if englishWords.contains(word[...]) { return true }
    for ending in ["s", "es", "ed", "d", "ing", "er", "ly"] where word.count > ending.count + 2 && word.hasSuffix(ending) {
        if englishWords.contains(word.dropLast(ending.count)) { return true }
    }
    return false
}
