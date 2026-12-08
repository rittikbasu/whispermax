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

/// An ordinary English word. The list already carries endings ("makes", "spaced").
func isEnglishWord(_ word: String) -> Bool { englishWords.contains(word.lowercased()[...]) }

/// How a name with digits is said, so it can be matched when the speech model writes the number out:
/// "T3Code" -> "T three Code", "GPT-4o" -> "GPT four o". Nil without digits, or for numbers past 99,
/// which have more than one way to be read ("2026").
public func spokenDigitsForm(_ text: String) -> String? {
    guard text.contains(where: { $0.isASCII && $0.isNumber }) else { return nil }
    let formatter = NumberFormatter()
    formatter.locale = Locale(identifier: "en_US")
    formatter.numberStyle = .spellOut
    var output = ""
    var digits = ""
    func flush() -> Bool {
        guard !digits.isEmpty else { return true }
        guard digits.count <= 2, let number = Int(digits),
              let words = formatter.string(from: NSNumber(value: number)) else { return false }
        output += " " + words.replacingOccurrences(of: "-", with: " ") + " "
        digits = ""
        return true
    }
    for character in text {
        if character.isASCII && character.isNumber {
            digits.append(character)
        } else {
            guard flush() else { return nil }
            output.append(character.isLetter || character == "'" || character == "’" ? character : " ")
        }
    }
    guard flush() else { return nil }
    let spoken = collapseWhitespace(in: output)
    return spoken.isEmpty ? nil : spoken
}
