import Engine
import Testing

@Test(arguments: [
    "Start, yes yes yes YES yes yes. End.",
    "Try again, try again, try again, try again!",
    "Keep it here. KEEP IT HERE! Keep it here, then wait.",
    Array(repeating: "Move the yellow folder to the shelf above the tall filing cabinet", count: 3).joined(separator: ". "),
])
func detectsConsecutiveTranscriptLoops(text: String) {
    #expect(BoostRetryReason.detect(in: text, audioSeconds: 3) == .repeatedRun)
}

@Test(arguments: [
    "Yes yes yes yes yes.",
    "Try again, try again, try again.",
    "Keep it here. Keep it there. Keep it here.",
    "Keep it here. Keep it here. Then leave.",
])
func ignoresEmphasisAndNonconsecutiveRepeats(text: String) {
    #expect(BoostRetryReason.detect(in: text, audioSeconds: 3) == nil)
}

@Test
func flagsOnlySeverelyShortTranscriptsForLongAudio() {
    #expect(BoostRetryReason.detect(in: "One moment.", audioSeconds: 9.99) == nil)
    #expect(BoostRetryReason.detect(in: "One moment.", audioSeconds: 10) == .tooFewWords)
    #expect(BoostRetryReason.detect(in: "One more moment would help.", audioSeconds: 10) == nil)
    #expect(BoostRetryReason.detect(in: "One more moment would help.", audioSeconds: 10.01) == .tooFewWords)
    #expect(BoostRetryReason.detect(in: "…", audioSeconds: 30) == .tooFewWords)
    #expect(BoostRetryReason.detect(in: "…", audioSeconds: 1) == nil)
}

@Test
func keepsBoostedNamesUnlessTheRetryIsClearlyBetter() {
    // A pause made the boosted text look short; the retry only lost the name.
    #expect(!BoostRetryReason.prefersRetry(.tooFewWords, boosted: "Run the model locally with Zorvane.",
                                           retry: "Run the model locally with Zorvan.", audioSeconds: 20))
    // The boost cut the dictation off; the retry has the rest.
    #expect(BoostRetryReason.prefersRetry(.tooFewWords, boosted: "Send the",
                                          retry: "Send the notes to the team before lunch.", audioSeconds: 20))
    #expect(BoostRetryReason.prefersRetry(.tooFewWords, boosted: "", retry: "Call Sam.", audioSeconds: 10))
    #expect(BoostRetryReason.prefersRetry(.repeatedRun, boosted: "Zorvane Zorvane Zorvane Zorvane Zorvane Zorvane",
                                          retry: "Zorvane is ready.", audioSeconds: 3))
    #expect(!BoostRetryReason.prefersRetry(.repeatedRun, boosted: "go go go go go go",
                                           retry: "go go go go go go go", audioSeconds: 3))
}
