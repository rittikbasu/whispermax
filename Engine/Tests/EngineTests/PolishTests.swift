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
func matchesHeardAsVariantsRegardlessOfCaseAndKeepsPunctuation() {
    let entry = WordDictionaryEntry(id: UUID(), text: "Kubernetes", createdAt: Date(), heardAs: ["cube and eighties"])

    #expect(polish("Cube And Eighties, please.", dictionary: [entry]) == "Kubernetes, please.")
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
