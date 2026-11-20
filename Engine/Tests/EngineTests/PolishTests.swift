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
