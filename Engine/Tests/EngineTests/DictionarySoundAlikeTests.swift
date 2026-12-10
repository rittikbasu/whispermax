@testable import Engine
import Foundation
import Testing

@Test(arguments: [
    ("Open CLAPT.", "Qlappt", "Open Qlappt."),
    ("Open CLAP.", "Qlapp", "Open Qlapp."),
    ("Open Qlapt.", "Qlappt", "Open Qlappt."),
    ("Ask \"Qlapt’s\" team.", "qLappT", "Ask \"qLappT’s\" team."),
    ("Qlapt? Then Qlapt.", "qlappt", "Qlappt? Then qlappt."),
    ("Try it. \"Qlapt!\"", "qlappt", "Try it. \"Qlappt!\""),
    ("Use \"Zornn Qlapt's\" plan.", "Zorne Qlappt", "Use \"Zorne Qlappt's\" plan."),
    ("Open ZR PT.", "Zer Pate", "Open Zer Pate."),
    ("Use GPU.", "Gupo", "Use GPU."),
    ("I am NOT sure.", "Nate", "I am NOT sure."),
    ("Give them a clap.", "Qlapp", "Give them a clap."),
    ("Leave a space.", "Spayce", "Leave a space."),
    ("Check the tail wind.", "Tayl Wynd", "Check the tail wind."),
    ("Call Zornn clap.", "Zorne Qlapp", "Call Zornn clap."),
    ("Call Zornn, Qlapt.", "Zorne Qlappt", "Call Zornn, Qlapt."),
    ("Use GPU and API.", "Qlappt", "Use GPU and API."),
    ("Show ZPTP.", "ZepatoPa", "Show ZepatoPa."),
    ("Show ZPT.", "Zuopeety", "Show ZPT."),
    ("Use Dusila, docile, and Dakela.", "Dacela", "Use Dacela, docile, and Dakela."),
    ("Use Dusela.", "Dacila", "Use Dacila."),
    ("Use Dusila.", "Dacyla", "Use Dacyla."),
])
func matchesSoundWithoutTouchingOrdinarySpeech(input: String, term: String, expected: String) {
    let entry = WordDictionaryEntry(id: UUID(), text: term, createdAt: .distantPast)
    #expect(polish(input, dictionary: [entry]) == expected)
}

@Test
func skipsAmbiguousSoundKeysAndKeepsKnownSpellings() {
    let dictionary = ["Qlappt", "Qelapette"].map { WordDictionaryEntry(id: UUID(), text: $0, createdAt: .distantPast) }
    #expect(polish("Use CLAPT and QLAPPT.", dictionary: dictionary) == "Use CLAPT and Qlappt.")

    let names = ["Qlapt Tools", "Qlappt"].map { WordDictionaryEntry(id: UUID(), text: $0, createdAt: .distantPast) }
    #expect(polish("Use QLAPT TOOLS.", dictionary: names) == "Use Qlapt Tools.")
}

@Test
func keepsExplicitHeardAsFixesAheadOfSoundMatches() {
    let dictionary = [
        WordDictionaryEntry(id: UUID(), text: "Qlappt", createdAt: .distantPast),
        WordDictionaryEntry(id: UUID(), text: "Team Qlapt", createdAt: .distantPast, heardAs: ["Zornn"]),
    ]
    #expect(polish("Use Zornn.", dictionary: dictionary) == "Use Team Qlapt.")
}

@Test
func revertingASoundSwapBlocksOnlyThatForm() throws {
    let entry = WordDictionaryEntry(id: UUID(), text: "Qlappt", createdAt: .distantPast)
    var dictionary = [entry], learning = CorrectionLearning()
    let raw = "Try Qlapt and Qlaapt today."
    let pasted = polish(raw, dictionary: dictionary)
    #expect(pasted == "Try Qlappt and Qlappt today.")

    let learned = learning.observe(corrections(from: pasted, to: "Try Qlapt and Qlappt today."),
                                   at: .now, dictionary: &dictionary) {
        #expect($0.healed == 1 && $0.rejected == 0)
    }
    #expect(learned == nil && dictionary == [entry])
    learning = try JSONDecoder().decode(CorrectionLearning.self, from: JSONEncoder().encode(learning))
    #expect(polish(raw, dictionary: dictionary, learning: learning) == "Try Qlapt and Qlappt today.")
    #expect(polish("Try \"qlapt's\" plan.", dictionary: dictionary, learning: learning) == "Try \"qlapt's\" plan.")

    learning.setBlocked(false, heard: "Qlapt", preferred: "Qlappt")
    #expect(polish(raw, dictionary: dictionary, learning: learning) == pasted)

    let added = try #require(learning.observe(corrections(from: "Try Qlapt today.", to: "Try Qlappt today."),
                                              at: .now, dictionary: &dictionary))
    learning.undo(added, dictionary: &dictionary)
    #expect(polish(raw, dictionary: dictionary, learning: learning) == "Try Qlapt and Qlappt today.")
}

@Test
func soundPassTakesAtMostFiveMillisecondsAtP95() {
    let text = """
        I tried calling CLAPT this morning but nobody answered. Could you send a note and ask them to \
        check the last draft before lunch? We still need to leave enough space for the pictures and \
        confirm the delivery time. If Zornn Qlapt needs another day, please let me know before the \
        meeting so I can tell the rest of the team and move the review to tomorrow afternoon.
        """
    let terms = ["Qlappt", "Zorne Qlappt"] + (1...98).map { "Varn\($0)et" }
    let mark: Character = "\u{E000}"
    _ = replaceSoundAlikes(in: text, terms: terms, marking: mark) // Warm the word list.
    let clock = ContinuousClock()
    let samples = (0..<100).map { _ in
        clock.measure { _ = replaceSoundAlikes(in: text, terms: terms, marking: mark) }
    }.sorted()
    let p95 = samples[94]
    print("Sound pass p95: \(p95)")
    #expect(p95 <= .milliseconds(5))
}
