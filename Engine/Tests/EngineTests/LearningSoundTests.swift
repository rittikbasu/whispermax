import Engine
import Testing

@Test(arguments: [
    ("Vasconex", "WhasperNex"),
    ("qavire", "Qahere"),
    ("Zypla", "Zyplab"),
])
func learnsNamesWithWeakConsonants(heard: String, preferred: String) {
    #expect(correctionsSoundSimilar(heard, preferred))
    let candidates = corrections(from: "Send it to \(heard) today.", to: "Send it to \(preferred) today.")
    var learner = CorrectionLearning(), dictionary: [WordDictionaryEntry] = []
    let learned = learner.observe(candidates, at: .now, dictionary: &dictionary)
    #expect(learned?.pairs.map(\.preferred) == [preferred])
    #expect(dictionary.first?.heardAs == [heard])
}

@Test(arguments: [("fine", "line"), ("very", "ferry"), ("have", "wave"), ("the", "then")])
func doesNotLearnOrdinaryWordEdits(heard: String, preferred: String) {
    let candidates = corrections(from: "It said \(heard) at first.", to: "It said \(preferred) at first.")
    var learner = CorrectionLearning(), dictionary: [WordDictionaryEntry] = []
    let learned = learner.observe(candidates, at: .now, dictionary: &dictionary)
    #expect(learned == nil && dictionary.isEmpty)
}

@Test
func doesNotEquateShortWordsJustByFoldingTheirInitialSound() {
    #expect(!correctionsSoundSimilar("very", "ferry"))
}
