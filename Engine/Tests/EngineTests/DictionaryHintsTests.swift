import Foundation
import Testing
@testable import Engine

@Test func picksDictionaryNamesAndSkipsCommonWords() {
    let excluded = ["Linear", "Ripple", "Harbor", "Modal", "Coda", "Notion", "Cursor", "good morning", "A1B"]
    let included = ["Vercel", "Marvessa", "Supabase", "Figma", "RailOne", "FogByteAPI", "whispermax",
                    "Vervex Studio", "Tailwind", "Zentra", "Bix", "OTQ", "Emra", "Good Morning", "early Kzorra"]
    #expect(Set(dictionaryBoostTerms(from: (excluded + included).map { entry($0) })) == Set(included))
}

@Test func ranksByLearnedDateAndDeduplicatesBeforeTakingTwoHundredTerms() {
    let entries = (0..<205).map { entry("Qworra\($0)", created: Double($0)) } + [
        entry("qworra0", created: 0, learned: 900),
        entry("Qworra1", created: 1, learned: 800),
        entry("Linear", created: 1_000),
    ]
    let terms = dictionaryBoostTerms(from: entries)
    #expect(terms.count == 200)
    #expect(terms.prefix(3).elementsEqual(["qworra0", "Qworra1", "Qworra204"]))
    #expect(terms.last == "Qworra7")
}

@Test func gatesOnMinimumLexicalConfidenceAndPreservesFormatting() {
    let text = "“Linear’s.”  Please email railway one."
    let output = gateDictionaryHints(original: text, rescored: "vercel Please Emra RailOne", edits: [
        .init(original: "railway one.", replacement: "RailOne"),
        .init(original: "email", replacement: "Emra"),
        .init(original: "“Linear’s.”", replacement: "vercel"),
    ], tokens: [
        ("“", 0.1), ("Lin", 0.95), ("ear", 0.89), ("’", 0.5), ("s", 0.99), (".”", 0.1),
        (" Please", 0.98), (" email", 0.9), ("▁railway", 0.99), (" one", 0.93), (".", 0.02),
    ])
    #expect(output.text == "“Vercel’s.”  Please email railway one.")
    #expect(output.accepted == 1)
    #expect(output.rejected == 2)
}

@Test func alignsRepeatedOccurrencesToTheirOwnConfidences() {
    let output = gateDictionaryHints(original: "rail one and rail one.", rescored: "RailOne and RailOne", edits: [
        .init(original: "rail one", replacement: "RailOne"),
        .init(original: "rail one.", replacement: "RailOne"),
    ], tokens: [("rail", 0.97), (" one", 0.96), (" and", 0.99), (" rail", 0.89), (" one.", 0.98)])
    #expect(output.text == "rail one and RailOne.")
    #expect(output.accepted == 1)
    #expect(output.rejected == 1)
}

@Test func rejectsAmbiguousEditsAndUnalignedTimings() {
    let contraction = DictionaryHintEdit(original: "rail rail", replacement: "rail")
    let ambiguous = gateDictionaryHints(original: "rail rail rail", rescored: "rail rail", edits: [contraction],
                                        tokens: [("rail", 0.2), (" rail", 0.9), (" rail", 0.99)])
    #expect(ambiguous.text == "rail rail rail")
    #expect(ambiguous.accepted == 0)
    #expect(ambiguous.rejected == 1)

    let unaligned = gateDictionaryHints(original: "rail one", rescored: "RailOne",
                                        edits: [.init(original: "rail one", replacement: "RailOne")],
                                        tokens: [("Rail", 0.2), (" one", 0.3)])
    #expect(unaligned.text == "rail one")
    #expect(unaligned.accepted == 0)
    #expect(unaligned.rejected == 1)
}

@Test func keepsSentencePunctuationAndRejectsEditsThatWouldDropInteriorPunctuation() {
    #expect(formatDictionaryHint("“Rail one!”", as: "railOne", sentenceStart: true) == "“railOne!”")
    #expect(formatDictionaryHint("rail one's,", as: "RailOne's", sentenceStart: false) == "RailOne's,")
    #expect(formatDictionaryHint("rail, one", as: "RailOne", sentenceStart: false) == nil)
    #expect(formatDictionaryHint("Rail’s one", as: "RailOne", sentenceStart: true) == nil)
    #expect(formatDictionaryHint("James's field", as: "Can't Yield", sentenceStart: true) == nil)
}

@Test func rejectsInvalidOrMissingLexicalConfidence() {
    for confidence: Float in [.nan, -0.01, 1.01, .infinity] {
        let output = gateDictionaryHints(original: "rail one", rescored: "RailOne",
                                         edits: [.init(original: "rail one", replacement: "RailOne")],
                                         tokens: [("rail", 0.1), (" one", confidence)])
        #expect(output.text == "rail one")
        #expect(output.rejected == 1)
    }
    let punctuation = gateDictionaryHints(original: "...", rescored: "Emra", edits: [.init(original: "...", replacement: "Emra")],
                                          tokens: [("...", 0.1)])
    #expect(punctuation.text == "...")
    #expect(punctuation.rejected == 1)
}

private func entry(_ text: String, created: Double = 0, learned: Double? = nil) -> WordDictionaryEntry {
    WordDictionaryEntry(id: UUID(), text: text, createdAt: Date(timeIntervalSince1970: created),
                        learnedAt: learned.map(Date.init(timeIntervalSince1970:)))
}

@Test func soundKeysMatchNamesTheModelMisspells() {
    #expect(soundKey("Zentrik") == soundKey("Sentrick"))
    #expect(soundKey("Lumabase") == soundKey("Loomerbase"))
    #expect(soundKey("Vorrel") == soundKey("Forel"))
    #expect(soundKey("Zentrik") != soundKey("Sandwich"))
}

@Test func replacesUnsureSoundAlikesWithDictionaryNames() {
    let text = "Ask Sentrick's team, then Lumor base and Zentra."
    let tokens: [(text: String, confidence: Float)] = [
        (" Ask", 0.99), (" Sen", 0.4), ("trick", 0.7), ("'s", 0.9), (" team", 0.98), (",", 0.5),
        (" then", 0.99), (" Lu", 0.6), ("mor", 0.8), (" base", 0.85), (" and", 0.99), (" Zentra", 0.99), (".", 0.9),
    ]
    let output = soundAlikeHints(text, original: text, tokens: tokens, terms: ["Zentrik", "Lumabase", "Zentra"])
    #expect(output.text == "Ask Zentrik's team, then Lumabase and Zentra.")
    #expect(output.replaced == 2)
}

@Test func leavesConfidentWordsShortSpansAndEarlierHintsAlone() {
    let tokens: [(text: String, confidence: Float)] = [(" Sentrick", 0.95), (" keep", 0.2), (" the", 0.2), (" TDT", 0.2)]
    let original = "Sentrick keep the TDT"
    #expect(soundAlikeHints(original, original: original, tokens: tokens, terms: ["Zentrik", "KPT", "TTK"]).replaced == 0)
    // A word the rescorer already changed has no low confidence to act on.
    let unsure: [(text: String, confidence: Float)] = [(" Sentrick", 0.2)]
    #expect(soundAlikeHints("Zentrick", original: "Sentrick", tokens: unsure, terms: ["Zentrik"]).replaced == 0)
}

@Test func keepsRealWordsThatSoundLikeNames() {
    func unsure(_ text: String) -> [(text: String, confidence: Float)] {
        text.split(separator: " ").map { (" " + $0, Float(0.5)) }
    }
    for (text, term) in [("I suppose the space is fine", "Supabase"), ("she makes a mix to the max", "Marcus"),
                         ("a real talent", "Tailwind"), ("the vessel left", "Vercel"), ("the cloud is full", "Claude")] {
        #expect(soundAlikeHints(text, original: text, tokens: unsure(text), terms: [term]).replaced == 0, "\(text)")
    }
}

@Test func keepsContractionsAndInteriorCapitals() {
    #expect(formatDictionaryHint("that's", as: "Thad", sentenceStart: false) == nil)
    #expect(formatDictionaryHint("Ipone", as: "iPhone", sentenceStart: true) == "iPhone")
    #expect(formatDictionaryHint("Zentric.", as: "zentrik", sentenceStart: true) == "Zentrik.")
    #expect(formatDictionaryHint("Sentrick's,", as: "Zentrik", sentenceStart: false) == "Zentrik's,")
}

@Test func takesInTheSpokenWordsANamePartlyReplaced() {
    let before = gateDictionaryHints(original: "use CLI proxy API now", rescored: "use CLI CLIProxyAPI now",
                                     edits: [.init(original: "proxy API", replacement: "CLIProxyAPI")],
                                     tokens: [("use", 0.99), (" CLI", 0.95), (" proxy", 0.6), (" API", 0.8), (" now", 0.99)])
    #expect(before.text == "use CLIProxyAPI now")
    let after = gateDictionaryHints(original: "the rail one app.", rescored: "the RailOne one app.",
                                    edits: [.init(original: "rail", replacement: "RailOne")],
                                    tokens: [("the", 0.99), (" rail", 0.5), (" one", 0.97), (" app.", 0.99)])
    #expect(after.text == "the RailOne app.")
    // A sentence break between them means they were never one name.
    let split = gateDictionaryHints(original: "it's CLI. proxy API", rescored: "it's CLI. CLIProxyAPI",
                                    edits: [.init(original: "proxy API", replacement: "CLIProxyAPI")],
                                    tokens: [("it's", 0.99), (" CLI.", 0.95), (" proxy", 0.6), (" API", 0.8)])
    #expect(split.text == "it's CLI. CLIProxyAPI")
}
