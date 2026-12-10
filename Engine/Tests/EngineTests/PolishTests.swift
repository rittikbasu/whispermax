import Engine
import Foundation
import Testing

@Test
func replacesHeardAsVariants() {
    let dictionary = [WordDictionaryEntry(
        id: UUID(), text: "Kubernetes", createdAt: Date(),
        heardAs: ["cube and eighties", "Cooper Netties"]
    )]

    #expect(polish("deploy it on cube and eighties today", dictionary: dictionary) == "deploy it on Kubernetes today")
    #expect(polish("use Cooper Netties", dictionary: dictionary) == "use Kubernetes")
}

@Test
func matchesNonEnglishHeardAsVariantsRegardlessOfCaseAndKeepsPunctuation() {
    let entry = WordDictionaryEntry(id: UUID(), text: "Vernoket", createdAt: Date(), heardAs: ["vernok eighties"])

    #expect(polish("Vernok Eighties, please.", dictionary: [entry]) == "Vernoket, please.")
}

@Test
func matchesHeardAsVariantsOnlyAtWordBoundaries() {
    let entry = WordDictionaryEntry(id: UUID(), text: "Kubernetes", createdAt: Date(), heardAs: ["cuber"])

    #expect(polish("cucumber cubers éCuber cuber2 cuber", dictionary: [entry]) == "cucumber cubers éCuber cuber2 Kubernetes")
}

@Test
func prefersLongestHeardAsVariantAcrossEntries() {
    let dictionary = [
        WordDictionaryEntry(id: UUID(), text: "Fluid", createdAt: Date(), heardAs: ["fluid", "use fluid"]),
        WordDictionaryEntry(id: UUID(), text: "FluidAudio", createdAt: Date(), heardAs: ["fluid audio"])
    ]

    #expect(polish("use fluid audio here", dictionary: dictionary) == "use FluidAudio here")
    #expect(polish("fluid audio and fluid", dictionary: dictionary) == "FluidAudio and Fluid")
}

@Test
func matchesRunsOfWhitespaceAndIgnoresBlankVariants() {
    let entry = WordDictionaryEntry(
        id: UUID(), text: "Kubernetes", createdAt: Date(),
        heardAs: ["", " \n\t ", "  cube and   eighties  "]
    )

    #expect(polish("use cube\n and   eighties, please", dictionary: [entry]) == "use Kubernetes, please")
    #expect(polish("use this, please", dictionary: [entry]) == "use this, please")
}

@Test
func insertsDictionaryTermsLiterally() {
    let entry = WordDictionaryEntry(id: UUID(), text: #"$1\Path"#, createdAt: Date(), heardAs: ["a path"])

    #expect(polish(#"use a path or $1\path"#, dictionary: [entry]) == #"use $1\Path or $1\Path"#)
}

@Test
func removesCaptionsAndNormalizesWhitespaceAndTermCasing() {
    let entry = WordDictionaryEntry(id: UUID(), text: "FluidAudio", createdAt: Date())

    #expect(polish("  i *laughter* use\n  fluidaudio  ", dictionary: [entry]) == "i use FluidAudio")
    #expect(polish("i use fluidaudio", dictionary: [entry]) == "i use FluidAudio")
}

@Test
func supportsDictionaryJSONWithoutHeardAs() throws {
    let json = """
        {"id":"00000000-0000-0000-0000-000000000001","text":"FluidAudio","createdAt":"2026-03-10T12:00:00Z"}
        """
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    var entry = try decoder.decode(WordDictionaryEntry.self, from: Data(json.utf8))

    #expect(entry.text == "FluidAudio")
    #expect(entry.heardAs == nil)
    #expect(entry.learnedAt == nil)

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let encoded = try #require(JSONSerialization.jsonObject(with: encoder.encode(entry)) as? [String: Any])
    #expect(encoded["heardAs"] == nil)

    entry.heardAs = ["fluid audio"]
    #expect(try decoder.decode(WordDictionaryEntry.self, from: encoder.encode(entry)) == entry)
}

@Test(arguments: Array("é١.,!?:;)]}\"'”’"))
func addsSpaceAfterLettersDigitsAndClosingPunctuation(character: Character) {
    #expect(adjustForInsertion("Hello.", before: String(character), after: "", dictionary: []) == " Hello.")
}

@Test(arguments: ["word ", "word\t", "word\n", "(", "—"])
func skipsSpaceAfterWhitespaceAndOtherPunctuation(before: String) {
    #expect(adjustForInsertion("Hello.", before: before, after: "", dictionary: []) == "Hello.")
}

@Test
func dropsFullStopOnlyWhenTextFollowsOnTheSameLine() {
    #expect(adjustForInsertion("Hello.", before: "", after: " today", dictionary: []) == "Hello")
    #expect(adjustForInsertion("Hello!", before: "", after: " today", dictionary: []) == "Hello!")
    #expect(adjustForInsertion("Hello.", before: "", after: " \t", dictionary: []) == "Hello.")
    #expect(adjustForInsertion("Hello.", before: "", after: " \r\nTomorrow", dictionary: []) == "Hello.")
}

@Test
func lowercasesOnlyCommonFunctionWordsInTheMiddleOfASentence() {
    #expect(adjustForInsertion("The test.", before: "Run", after: " again", dictionary: []) == " the test")
    #expect(adjustForInsertion("And wait.", before: "Run, ", after: "", dictionary: []) == "and wait.")
    #expect(adjustForInsertion("The test.", before: "Run. ", after: "", dictionary: []) == "The test.")
    #expect(adjustForInsertion("The test.", before: "Run! ", after: "", dictionary: []) == "The test.")
    #expect(adjustForInsertion("The test.", before: "Run? ", after: "", dictionary: []) == "The test.")
    #expect(adjustForInsertion("The test.", before: "Run\n ", after: "", dictionary: []) == "The test.")
    #expect(adjustForInsertion("The test.", before: " \t", after: "", dictionary: []) == "The test.")
    #expect(adjustForInsertion("Testing now.", before: "Run ", after: "", dictionary: []) == "Testing now.")
    #expect(adjustForInsertion("I will.", before: "Maybe ", after: "", dictionary: []) == "I will.")
    #expect(adjustForInsertion("I'm ready.", before: "Maybe ", after: "", dictionary: []) == "I'm ready.")
}

@Test
func preservesDictionaryWordCasingDuringInsertion() {
    let entry = WordDictionaryEntry(id: UUID(), text: "THE", createdAt: Date())

    #expect(adjustForInsertion("THE test.", before: "Run", after: "", dictionary: [entry]) == " THE test.")
}

@Test
func leavesTranscriptUnchangedWithMissingContextOrAnEmptyField() {
    #expect(adjustForInsertion("The test.", before: "Run", after: nil, dictionary: []) == "The test.")
    #expect(adjustForInsertion("The test.", before: nil, after: " again", dictionary: []) == "The test.")
    #expect(adjustForInsertion("The test.", before: "", after: "", dictionary: []) == "The test.")
}

@Test
func manualCorrectionsReusePreferredWordsAndKeepOnlyOneMeaningPerVariant() {
    let created = Date(timeIntervalSince1970: 1)
    let learned = Date(timeIntervalSince1970: 2)
    let existing = UUID()
    var dictionary = [
        WordDictionaryEntry(id: existing, text: "kloud kode", createdAt: created, heardAs: ["clawed code"]),
        WordDictionaryEntry(id: UUID(), text: "Cloud", createdAt: created, heardAs: ["Cloud Code", "c loud"])
    ]
    recordCorrection(" Kloud Kode ", for: "cloud  code", in: &dictionary, at: learned)
    recordCorrection("Kloud Kode", for: "CLOUD CODE", in: &dictionary, at: Date())
    recordCorrection("Kloud Kode", for: "Cloud Code", in: &dictionary, at: Date())

    #expect(dictionary.count == 2)
    #expect(dictionary[0].id == existing)
    #expect(dictionary[0].createdAt == created)
    #expect(dictionary[0].learnedAt == learned)
    #expect(dictionary[0].heardAs == ["clawed code", "cloud code", "CLOUD CODE", "Cloud Code"])
    #expect(dictionary[1].heardAs == ["c loud"])
    #expect(polish("Try cloud code and c loud", dictionary: dictionary) == "Try Kloud Kode and Cloud")
}

@Test
func aManualCapitalizationCorrectionDoesNotAddAVariantOfItself() {
    var dictionary: [WordDictionaryEntry] = []
    let now = Date()
    recordCorrection("SwiftUI", for: "swiftui", in: &dictionary, at: now)
    #expect(dictionary.first?.learnedAt == now)
    #expect(dictionary.first?.heardAs == [])
    #expect(polish("swiftui", dictionary: dictionary) == "SwiftUI")
}

@Test
func manualAccentCorrectionAppliesWithoutChangingOtherWords() {
    var dictionary: [WordDictionaryEntry] = []
    recordCorrection("résumé", for: "resume", in: &dictionary, at: .now)
    #expect(dictionary.first?.heardAs == ["resume"])
    #expect(polish("RESUME, resumed, résumé", dictionary: dictionary) == "RESUME, resumed, résumé")
    recordCorrection("résumé", for: "resumé", in: &dictionary, at: .now)
    #expect(dictionary.first?.heardAs == ["resume", "resumé"])
    let saved = dictionary
    recordCorrection("résumé", for: "resumé", in: &dictionary, at: .now)
    #expect(dictionary == saved)
    #expect(polish("resume and resumé", dictionary: dictionary) == "résumé and résumé")
}

@Test
func learnedNamesDoNotRecaseOrdinaryWords() {
    let learned = WordDictionaryEntry(id: UUID(), text: "Mint", createdAt: Date(), heardAs: ["M1nt"], automaticallyAdded: true)
    let manual = WordDictionaryEntry(id: UUID(), text: "Mint", createdAt: Date(), heardAs: ["M1nt"], automaticallyAdded: false)

    #expect(polish("Open M1nt with fresh mint", dictionary: [learned]) == "Open Mint with fresh mint")
    #expect(polish("Open M1nt with fresh mint", dictionary: [manual]) == "Open Mint with fresh Mint")
}

@Test
func keepsWordsApartWhenInsertingBeforeAWord() {
    #expect(adjustForInsertion("Hello.", before: "", after: "world", dictionary: []) == "Hello ")
    #expect(adjustForInsertion("Hello", before: "Say ", after: "2 times", dictionary: []) == "Hello ")
    #expect(adjustForInsertion("Hello.", before: "", after: " world", dictionary: []) == "Hello")
}

@Test func matchesNamesWithDigitsWhenTheNumberIsSaidAsAWord() {
    #expect(spokenDigitsForm("Z3Lab") == "Z three Lab")
    #expect(spokenDigitsForm("Vex-4o") == "Vex four o")
    #expect(spokenDigitsForm("Kor21") == "Kor twenty one")
    #expect(spokenDigitsForm("Mirelle") == nil)
    #expect(spokenDigitsForm("Bay2026") == nil)

    let dictionary = [
        WordDictionaryEntry(id: UUID(), text: "Z3Lab", createdAt: .distantPast, heardAs: ["Z3 lab"]),
        WordDictionaryEntry(id: UUID(), text: "Q7Studio", createdAt: .distantPast),
        WordDictionaryEntry(id: UUID(), text: "1Ledger", createdAt: .distantPast),
    ]
    #expect(polish("Open Z three lab, then Z3 lab and q seven studio.", dictionary: dictionary)
        == "Open Z3Lab, then Z3Lab and Q7Studio.")
    // Said as everyday words, a name with digits stays as said.
    #expect(polish("I keep one ledger and three apples.", dictionary: dictionary) == "I keep one ledger and three apples.")
}

@Test
func joinsSpokenWordsThatSpellADictionaryName() {
    let dictionary = ["DraxCloud", "Zentrabase", "Q7Studio", "Anyway"].map {
        WordDictionaryEntry(id: UUID(), text: $0, createdAt: Date())
    }

    #expect(polish("open drax cloud now", dictionary: dictionary) == "open DraxCloud now")
    #expect(polish("ask zen tra base.", dictionary: dictionary) == "ask Zentrabase.")
    #expect(polish("\"Drax cloud's\" plan", dictionary: dictionary) == "\"DraxCloud's\" plan")
    #expect(polish("q7 studio is up", dictionary: dictionary) == "Q7Studio is up")
    #expect(polish("drax, cloud and any way", dictionary: dictionary) == "drax, cloud and any way")
}

@Test
func joinLeavesOrdinarySpeechAndExplicitFixesAlone() {
    let entries = [
        WordDictionaryEntry(id: UUID(), text: "Apart", createdAt: Date()),
        WordDictionaryEntry(id: UUID(), text: "DraxCloud", createdAt: Date()),
        WordDictionaryEntry(id: UUID(), text: "Drax", createdAt: Date(), heardAs: ["tracks"]),
        WordDictionaryEntry(id: UUID(), text: "Zorvane", createdAt: Date()),
        WordDictionaryEntry(id: UUID(), text: "ZorVane", createdAt: Date()),
    ]

    #expect(polish("I need a part", dictionary: entries) == "I need a part")
    #expect(polish("tracks cloud", dictionary: entries) == "Drax cloud")
    #expect(polish("drax/cloud is up", dictionary: entries) == "Drax/cloud is up")
    #expect(polish("zor vane", dictionary: entries) == "zor vane")
    #expect(polish("ｄｒａｘ cloud", dictionary: entries) == "DraxCloud")

    let mapped = [
        WordDictionaryEntry(id: UUID(), text: "DraxCloud", createdAt: Date(), heardAs: ["drax kloud"]),
        WordDictionaryEntry(id: UUID(), text: "Project Nimbus", createdAt: Date(), heardAs: ["drax cloud"]),
    ]
    #expect(polish("drax cloud", dictionary: mapped) == "Project Nimbus")
    let starred = [WordDictionaryEntry(id: UUID(), text: "*DraxCloud*", createdAt: Date())]
    #expect(polish("drax cloud", dictionary: starred) == "*DraxCloud*")
    #expect(polish("drax *cough* cloud", dictionary: entries) == "DraxCloud")
    #expect(polish("start *background\nnoise* now", dictionary: entries) == "start now")
    let phrase = [
        WordDictionaryEntry(id: UUID(), text: "DraxCloud", createdAt: Date()),
        WordDictionaryEntry(id: UUID(), text: "Contact drax cloud Support", createdAt: Date(), heardAs: ["the vendor"]),
    ]
    #expect(polish("ask the vendor", dictionary: phrase) == "ask Contact drax cloud Support")
    let accented = [WordDictionaryEntry(id: UUID(), text: "\u{0301}Zed", createdAt: Date(), heardAs: ["zee"])]
    #expect(!polish("ask zee", dictionary: accented).unicodeScalars.contains("\u{E000}"))
}
