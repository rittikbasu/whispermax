import Foundation

private let englishWords: Set<Substring> = {
    guard let url = Bundle.module.url(forResource: "EnglishWords", withExtension: "txt"),
          let words = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    return Set(words.split(separator: "\n"))
}()

/// An ordinary English word. The list already carries endings ("makes", "spaced") but not contractions ("he'll").
func isEnglishWord(_ word: String) -> Bool {
    let lower = word.lowercased().replacingOccurrences(of: "’", with: "'")
    if englishWords.contains(lower[...]) { return true }
    if lower.hasSuffix("n't") { return ["ca", "wo", "sha"].contains(String(lower.dropLast(3))) || isEnglishWord(String(lower.dropLast(3))) }
    for ending in ["'s", "'ll", "'re", "'ve", "'d", "'m"] where lower.hasSuffix(ending) && lower.count > ending.count {
        return lower == "i'm" || englishWords.contains(lower.dropLast(ending.count))
    }
    return false
}

/// Shouted or acronym-like. "I" and "A" are ordinary words, not capitals.
func isAllCaps<S: StringProtocol>(_ word: S) -> Bool {
    word.count > 1 && word.contains(where: \.isUppercase) && !word.contains(where: \.isLowercase)
}

func heardAsIsCaseSensitive(_ phrase: String) -> Bool {
    let words = wordRanges(phrase)
    return !words.isEmpty && words.allSatisfy { isEnglishWord(String(phrase[$0])) }
}

func sameHeardForm(_ original: String, _ other: String) -> Bool {
    let a = collapseWhitespace(in: original), b = collapseWhitespace(in: other)
    return heardAsIsCaseSensitive(a) ? a == b : a.caseInsensitiveCompare(b) == .orderedSame
}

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
