import Engine
import Foundation
import Testing

@Test
func learnsANonWordOnTheFirstCorrection() throws {
    let pair = try #require(correction(from: "Please call Brinlow today.", to: "Please call Brynlow today."))
    let now = Date()
    var learning = CorrectionLearning()
    var dictionary: [WordDictionaryEntry] = []

    #expect(learning.observe(pair, dictation: UUID(), at: now, isRealWord: { _ in false }, dictionary: &dictionary) != nil)
    #expect(dictionary.count == 1)
    #expect(dictionary.first?.text == "Brynlow")
    #expect(dictionary.first?.heardAs == ["Brinlow"])
    #expect(dictionary.first?.learnedAt == now)
    #expect(polish("Call brinlow again.", dictionary: dictionary) == "Call Brynlow again.")
}

@Test
func realWordCorrectionNeedsTwoDistinctDictationsWithinThirtyDays() throws {
    let pair = try #require(correction(from: "Please check the cash today.", to: "Please check the cache today."))
    let now = Date()
    let first = UUID(), second = UUID()
    var learning = CorrectionLearning()
    var dictionary: [WordDictionaryEntry] = []

    #expect(learning.observe(pair, dictation: first, at: now, isRealWord: { _ in true }, dictionary: &dictionary) == nil)
    #expect(learning.observe(pair, dictation: first, at: now, isRealWord: { _ in true }, dictionary: &dictionary) == nil)
    #expect(dictionary.isEmpty)

    learning = try JSONDecoder().decode(CorrectionLearning.self, from: JSONEncoder().encode(learning))
    let expired = now.addingTimeInterval(30 * 24 * 60 * 60)
    #expect(learning.observe(pair, dictation: second, at: expired, isRealWord: { _ in true }, dictionary: &dictionary) == nil)
    #expect(learning.observe(pair, dictation: UUID(), at: expired, isRealWord: { _ in true }, dictionary: &dictionary) != nil)
    #expect(dictionary.first?.heardAs == ["cash"])
}

@Test
func ignoresRewritesAndCapitalizationOrPunctuationChanges() {
    #expect(correction(from: "The wind shall blow away the rain.", to: "The sun will shine through every cloud.") == nil)
    #expect(correction(from: "Call me Ishmael.", to: "Call me ISHMAEL!") == nil)
    #expect(correction(from: "Call me Ishmael.", to: "Call me Ish-mael.") == nil)
}

@Test
func ignoresEditsOutsideTheVerifiedSpan() throws {
    let before = "An older sentence appears in the same document. "
    let pasted = "Please call Brinlow today."
    let after = " The final sentence stays in place."
    let span = try #require(PastedSpan(text: pasted, in: before + pasted + after, at: before.utf16.count))
    let edit = try #require(span.edit(in: "An edited sentence appears in the same document. " + pasted + after))
    #expect(correction(from: pasted, to: edit) == nil)
    #expect(span.edit(in: before + "Please call Brynlow today." + after) == "Please call Brynlow today.")
    #expect(span.edit(in: before + pasted) == nil)
}

@Test
func undoRemovesOnlyTheLearnedVariantAndBlocksThePair() throws {
    let pair = try #require(correction(from: "Please call Brinlow today.", to: "Please call Brynlow today."))
    let now = Date()
    let existing = WordDictionaryEntry(id: UUID(), text: "Brynlow", createdAt: now, heardAs: ["Breenlo"])
    for startingDictionary in [[], [existing]] {
        var learning = CorrectionLearning()
        var dictionary = startingDictionary
        let learned = try #require(learning.observe(pair, dictation: UUID(), at: now, isRealWord: { _ in false }, dictionary: &dictionary))

        learning.undo(learned, dictionary: &dictionary)
        #expect(dictionary == startingDictionary)
        learning = try JSONDecoder().decode(CorrectionLearning.self, from: JSONEncoder().encode(learning))
        #expect(learning.observe(pair, dictation: UUID(), at: now, isRealWord: { _ in false }, dictionary: &dictionary) == nil)
        #expect(dictionary == startingDictionary)
    }
}

@Test(arguments: [
    ("Brinlow", "Brynlow", true),
    ("Qwibble", "Quibble", true),
    ("cash", "cache", true),
    ("Midsumer", "Midsummer", true),
    ("recieve", "receive", true),
    ("Sofoklees", "Sophocles", true),
    ("the pea", "theatre", false),
    ("ferry", "forge", false),
    ("pippin", "thunder", false),
    ("Ish-mael", "ISHMAEL", false),
])
func similarity(heard: String, preferred: String, expected: Bool) {
    #expect(correctionsSoundSimilar(heard, preferred) == expected)
}

@Test
func preservesThePhraseAndLeavesOrdinaryCloudAlone() throws {
    let pair = try #require(correction(from: "Use cloud garden today.", to: "Use Claude Garden today."))
    #expect(pair.heard == "cloud garden")
    #expect(pair.preferred == "Claude Garden")
    var learning = CorrectionLearning()
    var dictionary: [WordDictionaryEntry] = []
    #expect(learning.observe(pair, dictation: UUID(), at: .now, isRealWord: { _ in true }, dictionary: &dictionary) == nil)
    #expect(learning.observe(pair, dictation: UUID(), at: .now, isRealWord: { _ in true }, dictionary: &dictionary) != nil)
    #expect(polish("The cloud blocks the sun. Use cloud garden here.", dictionary: dictionary)
            == "The cloud blocks the sun. Use Claude Garden here.")
}

@Test
func coalescesRepeatedCorrectionsAndRejectsMixedOrAmbiguousEdits() throws {
    let repeated = try #require(correction(from: "Check the cash and then the cash again.",
                                           to: "Check the cache and then the cache again."))
    #expect(repeated == correction(from: "Check the cash again.", to: "Check the cache again."))
    #expect(correction(from: "Call Brinlow and then Kordel.", to: "Call Brynlow and then Kerdel.") == nil)
    #expect(correction(from: "Let's visit Brinlow", to: "Let's visit Brynlow at") == nil)
    let joined = try #require(correction(from: "Let's visit Brin Lowe today.", to: "Let's visit Brynlow today."))
    #expect(joined.heard == "Brin Lowe")
    #expect(joined.preferred == "Brynlow")
}
