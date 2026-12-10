import Engine
import Foundation
import Testing

@Test(arguments: [
    ("Please call Kworra today.", "Please call Quorra today.", 1, "Kworra", "Quorra"),
    ("Please open Klodfen now.", "Please open Kloudfen now.", 1, "Klodfen", "Kloudfen"),
    ("Please call Cabin today.", "Please call Cabyn today.", 0, "", ""),
    ("Use quilnote for this.", "Use Quill Note for this.", 1, "quilnote", "Quill Note"),
    ("Open zornkit now.", "Open ZornKit now.", 1, "zornkit", "ZornKit"),
    ("Please open cloud code now.", "Please open Kloud Kode now.", 0, "", ""),
    ("Please call the a p i.", "Please call the API.", 1, "a p i", "API"),
    ("Open the data app.", "Open the Dayta app.", 0, "", ""),
    ("opened login", "OpenEd login", 0, "", ""),
    ("Use the data.", "Use the Dayta.", 0, "", ""),
    ("Meet on Tuesday.", "Meet on Thursday.", 0, "", ""),
    ("Meet Tuesday morning.", "Meet Thursday morning.", 0, "", ""),
    ("I want the report.", "I wanted the report.", 0, "", ""),
    ("Click the button again.", "Click the buttons again.", 0, "", ""),
    ("Put it there now.", "Put it their now.", 0, "", ""),
    ("I hear the news.", "I here the news.", 0, "", ""),
    ("Please check the cash today.", "Please check the cache today.", 0, "", ""),
    ("Please call pin today.", "Please call pint today.", 0, "", ""),
    ("Tell us the plan.", "Tell US the plan.", 0, "", ""),
    ("Choose a big box.", "Choose a large box.", 0, "", ""),
    ("Open item 123 again.", "Open item 124 again.", 0, "", ""),
    ("The wind shall blow away the rain.", "The sun will shine through every cloud.", 0, "", ""),
    ("Kworra", "Quorra", 0, "", ""),
    ("Please call Kworra today.", "Please call Quorra today too.", 1, "Kworra", "Quorra"),
    ("Please and kindly call Kworra today before lunch.", "Please call Quorra today.", 1, "Kworra", "Quorra"),
    ("Tell us now.", "Tell US now.", 0, "", ""),
    ("Ask Mirelloe today.", "Ask Mirellow today.", 1, "Mirelloe", "Mirellow"),
])
func learnsAfterOneFix(pasted: String, edited: String, expected: Int, heard: String, preferred: String) {
    let candidates = corrections(from: pasted, to: edited)
    let now = Date()
    var learning = CorrectionLearning()
    var dictionary: [WordDictionaryEntry] = []
    for count in 1...2 {
        let learned = learning.observe(candidates, at: now, dictionary: &dictionary)
        #expect((learned != nil) == (count == expected))
        #expect(dictionary.map(\.text) == (expected > 0 && count >= expected ? [preferred] : []))
        if let learned {
            #expect(learned.pairs.map(\.heard) == [heard])
            #expect(learned.pairs.map(\.preferred) == [preferred])
            #expect(dictionary.first?.heardAs == [heard])
            #expect(dictionary.first?.learnedAt == now)
        }
    }
}

@Test
func dictionaryWordsAreOrdinaryAndHeardFormsCannotBeReassigned() {
    let candidates = corrections(from: "Use dayta app.", to: "Use Daytah app.")
    let entry = WordDictionaryEntry(id: UUID(), text: "Dayta Tools", createdAt: .now, heardAs: ["dayta"])
    var learning = CorrectionLearning()
    var dictionary = [entry]
    for _ in 0..<2 {
        #expect(learning.observe(candidates, at: .now, dictionary: &dictionary) == nil)
    }
    #expect(dictionary == [entry])
}

@Test
func ignoresEditsOutsideTheVerifiedSpan() throws {
    let before = "An older sentence appears in the same document. "
    let pasted = "Please call Brinlow today."
    let after = " The final sentence stays in place."
    let span = try #require(PastedSpan(text: pasted, in: before + pasted + after, at: before.utf16.count))
    let edit = try #require(span.edit(in: "An edited sentence appears in the same document. " + pasted + after))
    #expect(corrections(from: pasted, to: edit).isEmpty)
    #expect(span.edit(in: before + "Please call Brynlow today." + after) == "Please call Brynlow today.")
    #expect(span.edit(in: before + pasted) == nil)
}

@Test
func learnsAndUndoesTheBatchTogether() throws {
    let candidates = corrections(from: "Call Kworra and then Daytah today.", to: "Call Quorra and then Dayta today.")
    let now = Date()
    let existing = WordDictionaryEntry(id: UUID(), text: "Quorra", createdAt: now, heardAs: ["Korra"])
    var learning = CorrectionLearning()
    var dictionary = [existing]
    let learned = try #require(learning.observe(candidates, at: now, dictionary: &dictionary))
    #expect(learned.pairs.map(\.preferred) == ["Quorra", "Dayta"])
    #expect(dictionary.map(\.heardAs) == [["Korra", "Kworra"], ["Daytah"]])

    learning.undo(learned, dictionary: &dictionary, block: false)
    #expect(dictionary == [existing])
    let relearned = try #require(learning.observe(candidates, at: now, dictionary: &dictionary))
    learning.undo(relearned, dictionary: &dictionary)
    #expect(dictionary == [existing])
    learning = try JSONDecoder().decode(CorrectionLearning.self, from: JSONEncoder().encode(learning))
    #expect(learning.observe(candidates, at: now, dictionary: &dictionary) == nil)
    #expect(dictionary == [existing])
}

@Test
func removalBlocksThePairUntilItIsManuallyAddedAgain() throws {
    let candidates = corrections(from: "Please call Kworra today.", to: "Please call Quorra today.")
    let now = Date()
    var learning = CorrectionLearning()
    var dictionary: [WordDictionaryEntry] = []
    _ = try #require(learning.observe(candidates, at: now, dictionary: &dictionary))
    let entry = dictionary.removeFirst()
    let heard = try #require(entry.heardAs?.first)
    learning.setBlocked(true, heard: heard, preferred: entry.text)
    learning = try JSONDecoder().decode(CorrectionLearning.self, from: JSONEncoder().encode(learning))
    #expect(learning.observe(candidates, at: now, dictionary: &dictionary) == nil)
    #expect(dictionary.isEmpty)

    recordCorrection(entry.text, for: heard, in: &dictionary, at: now)
    learning.setBlocked(false, heard: heard, preferred: entry.text)
    #expect(dictionary.first?.heardAs == ["Kworra"])
    #expect(learning == CorrectionLearning())
}

@Test
func polishAppliesALearnedWordEverywhere() {
    var learning = CorrectionLearning()
    var dictionary: [WordDictionaryEntry] = []
    _ = learning.observe(corrections(from: "Please send it to Kworra tomorrow.", to: "Please send it to Quorra tomorrow."),
                         at: .now, dictionary: &dictionary)
    #expect(dictionary.map(\.text) == ["Quorra"])
    #expect(polish("ask kworra about it", dictionary: dictionary) == "ask Quorra about it")
}

@Test(arguments: [("Cabin", "Cabyn"), ("data", "Dayta"), ("us", "US"), ("cloud code", "Kloud Kode")])
func logsRealWordRejections(heard: String, preferred: String) {
    var learning = CorrectionLearning(), dictionary: [WordDictionaryEntry] = []
    let candidates = corrections(from: "Please check the \(heard) again today.", to: "Please check the \(preferred) again today.")
    let learned = learning.observe(candidates, at: .now, dictionary: &dictionary) {
        #expect($0.rejections == [.realWord: 1])
    }
    #expect(learned == nil && dictionary.isEmpty)
}

@Test
func learnsAllCapsWithTheBundledWordList() throws {
    var learning = CorrectionLearning(), dictionary: [WordDictionaryEntry] = []
    let candidates = corrections(from: "Try CLAPT today.", to: "Try Qlappt today.")
    let learned = try #require(learning.observe(candidates, at: .now, dictionary: &dictionary))
    #expect(learned.pairs.map(\.heard) == ["CLAPT"])
    #expect(polish("Try CLAPT or clapt today.", dictionary: dictionary) == "Try Qlappt or Qlappt today.")
}

@Test(arguments: ["CLAP", "ClAp"])
func learnsOddCasingOfEnglishWordsExactly(heard: String) throws {
    let entry = WordDictionaryEntry(id: UUID(), text: "Zappt", createdAt: .distantPast)
    var learning = CorrectionLearning(), dictionary = [entry]
    let candidates = corrections(from: "Try \(heard) today.", to: "Try Zappt today.")
    let learned = try #require(learning.observe(candidates, at: .now, dictionary: &dictionary))
    #expect(dictionary.first?.heardAs == [heard])
    #expect(polish("Try \(heard), clap or Clap.", dictionary: dictionary) == "Try Zappt, clap or Clap.")
    learning.undo(learned, dictionary: &dictionary)
    #expect(dictionary == [entry])
    #expect(polish("Try \(heard) today.", dictionary: dictionary) == "Try \(heard) today.")
}

@Test
func learnsAnExistingTermSeparatelyFromAnAdjacentJoin() throws {
    let entry = WordDictionaryEntry(id: UUID(), text: "Zappt", createdAt: .distantPast)
    var learning = CorrectionLearning(), dictionary = [entry]
    let candidates = corrections(from: "Can you go through the ZAP code base", to: "Can you go through the Zappt codebase")
    let learned = try #require(learning.observe(candidates, at: .now, dictionary: &dictionary))
    #expect(learned.pairs.map(\.heard) == ["ZAP", "code base"])
    #expect(learned.pairs.map(\.preferred) == ["Zappt", "codebase"])
    #expect(dictionary.map(\.text) == ["Zappt", "codebase"])
    #expect(dictionary.first?.id == entry.id)
    #expect(dictionary.first?.heardAs == ["ZAP"])
    #expect(polish("Try ZAP, zap or Zap.", dictionary: dictionary) == "Try Zappt, zap or Zap.")
}

@Test(arguments: [false, true])
func learnsANewTwoWordNameTogetherUnlessOneWordIsAlreadyKnown(known: Bool) throws {
    let entry = WordDictionaryEntry(id: UUID(), text: "Brynlow", createdAt: .distantPast)
    var learning = CorrectionLearning(), dictionary = known ? [entry] : []
    let candidates = corrections(from: "Can you send this over to Kworra Brinlow sometime today?",
                                 to: "Can you send this over to Quorra Brynlow sometime today?")
    let learned = try #require(learning.observe(candidates, at: .now, dictionary: &dictionary))
    #expect(learned.pairs.map(\.heard) == (known ? ["Kworra", "Brinlow"] : ["Kworra Brinlow"]))
    #expect(learned.pairs.map(\.preferred) == (known ? ["Quorra", "Brynlow"] : ["Quorra Brynlow"]))
    #expect(dictionary.map(\.text) == (known ? ["Brynlow", "Quorra"] : ["Quorra Brynlow"]))
}

@Test
func doesNotLearnAnExpansionOfAnExistingTermWhenItCannotSplit() {
    let entry = WordDictionaryEntry(id: UUID(), text: "Zappt", createdAt: .distantPast)
    var learning = CorrectionLearning(), dictionary = [entry]
    let candidates = corrections(from: "Can you go through the Zapptcodebase", to: "Can you go through the Zappt codebase")
    #expect(candidates.map(\.pair.preferred) == ["Zappt codebase"])
    #expect(learning.observe(candidates, at: .now, dictionary: &dictionary) == nil)
    #expect(dictionary == [entry])
}

@Test
func existingUserEntryLearnsUnrelatedHeardFormAndHonorsUndo() throws {
    let now = Date.now
    let entry = WordDictionaryEntry(id: UUID(), text: "Zappt", createdAt: now)
    var learning = CorrectionLearning(), dictionary: [WordDictionaryEntry] = []
    let candidates = corrections(from: "Please try Frindle today.", to: "Please try Zappt today.")
    let unrelated = learning.observe(candidates, at: now, dictionary: &dictionary) {
        #expect($0.rejections == [.notSimilar: 1])
    }
    #expect(unrelated == nil)

    dictionary = [entry]
    let learned = try #require(learning.observe(candidates, at: now, dictionary: &dictionary))
    #expect(dictionary.first?.id == entry.id)
    #expect(polish("Please try frindle today.", dictionary: dictionary) == "Please try Zappt today.")
    learning.undo(learned, dictionary: &dictionary)
    #expect(dictionary == [entry])
    let blocked = learning.observe(candidates, at: now, dictionary: &dictionary) {
        #expect($0.rejections == [.blocked: 1])
    }
    #expect(blocked == nil)

    let ordinary = corrections(from: "Please try clap today.", to: "Please try Zappt today.")
    let realWord = learning.observe(ordinary, at: now, dictionary: &dictionary) {
        #expect($0.rejections == [.realWord: 1])
    }
    #expect(realWord == nil)
}

@Test(arguments: [
    ("Brinlow", "Brynlow", true),
    ("Qwibble", "Quibble", true),
    ("cash", "cache", true),
    ("Midsumer", "Midsummer", true),
    ("recieve", "receive", true),
    ("Zofoklees", "Zophocles", true),
    ("Dusila", "Dacela", true),
    ("the pea", "theatre", false),
    ("ferry", "forge", false),
    ("pippin", "thunder", false),
    ("Zosh-mael", "ZOSHMAEL", false),
])
func similarity(heard: String, preferred: String, expected: Bool) {
    #expect(correctionsSoundSimilar(heard, preferred) == expected)
}

@Test
func coalescesRepeatedPairsAndDropsConflictsAndRewrites() {
    let repeated = corrections(from: "Call Kworra and then Kworra again.", to: "Call Quorra and then Quorra again.")
    #expect(repeated.map(\.pair.preferred) == ["Quorra"])
    #expect(corrections(from: "Call Kworra and then Kworra again.", to: "Call Quorra and then Kwarra again.").isEmpty)
    #expect(corrections(from: "Visit Brinlow", to: "Visit Brynlow at").isEmpty)
    #expect(corrections(from: "Call Kworra and Kworra or Kworra then Kworra again.",
                        to: "Call Quorra and Quorra or Quorra then Quorra again.").isEmpty)
    #expect(corrections(from: "Cloud code here.", to: "Kloud Kode here.").isEmpty)
}

@Test(arguments: [
    ("Please call Kworra today.", "Please call Quorra today too.", 2, false),
    ("Please call Kworra today.", "Please call today.", 1, false),
    ("Cloud code here.", "Kloud Kode here.", 1, true),
    ("Call Kworra and Kworra or Kworra then Kworra again.", "Call Quorra and Quorra or Quorra then Quorra again.", 4, true),
    ("a b c d e f g h i", "a b c d w x y z i", 1, true),
    ("Message Kworra tomorrow.", "Message", 1, true),
])
func countsChangedGroupsEvenWhenDiffRejectsTheEdit(pasted: String, edited: String, changes: Int, tooMuch: Bool) {
    let diff = correctionDiff(from: pasted, to: edited)
    #expect(diff.changes == changes)
    #expect(diff.tooMuch == tooMuch)
    if tooMuch { #expect(diff.candidates.isEmpty) }
}

@Test(arguments: [
    ("Can it get Z3 Bane right?", "Can it get Z3Vane right?", ["Z3Vane"]),
    ("Book it on Rail One today.", "Book it on RailOne today.", ["RailOne"]),
    ("Book it on rail one today.", "Book it on Rail One today.", []),
    ("I want the rail one day.", "I want the railone day.", ["railone"]),
    ("I want the rail one day.", "I want the railroad day.", []),
    ("Can it get sun bloom right?", "Can it get sunbloom right?", ["sunbloom"]),
])
func digitsAreNotWordsAndJoinedNamesAreSafe(pasted: String, edited: String, learned: [String]) {
    var learning = CorrectionLearning()
    var dictionary: [WordDictionaryEntry] = []
    _ = learning.observe(corrections(from: pasted, to: edited), at: .now, dictionary: &dictionary)
    #expect(dictionary.map(\.text) == learned)
}

@Test(arguments: [false, true])
func protectsAndHealsDictionarySpellings(manual: Bool) throws {
    func candidates(_ heard: String, _ preferred: String) -> [CorrectionCandidate] {
        corrections(from: "Can it get \(heard) right?", to: "Can it get \(preferred) right?")
    }
    let now = Date()
    var learning = CorrectionLearning(), dictionary: [WordDictionaryEntry] = []
    if manual {
        dictionary.append(.init(id: UUID(), text: "Z3Vane", createdAt: now))
    }
    let forward = candidates("Z3 vane", "Z3Vane")
    _ = try #require(learning.observe(forward, at: now, dictionary: &dictionary))
    let ownSpelling = learning.observe(candidates("z3vane", "Z3 bane"), at: now, dictionary: &dictionary) {
        #expect($0.rejections == [.ownSpelling: 1])
    }
    #expect(ownSpelling == nil)
    #expect(dictionary.first?.heardAs == ["Z3 vane"])
    let healed = learning.observe(candidates("Z3Vane", "Z3 vane"), at: now, dictionary: &dictionary) {
        #expect($0.healed == 1 && $0.rejected == 0)
    }
    #expect(healed == nil)
    #expect(dictionary.map(\.text) == (manual ? ["Z3Vane"] : []))
    #expect(dictionary.first?.heardAs?.isEmpty ?? true)
    learning = try JSONDecoder().decode(CorrectionLearning.self, from: JSONEncoder().encode(learning))
    let blocked = learning.observe(forward, at: now, dictionary: &dictionary) {
        #expect($0.rejections == [.blocked: 1])
    }
    #expect(blocked == nil)
}

@Test(arguments: [
    ("Can I send it today?", "Can Zappt send it today?"),
    ("He’ll call after lunch.", "She’ll call after lunch."),
    ("He'll call after lunch.", "She'll call after lunch."),
    ("We don’t need it.", "We didn’t need it."),
])
func neverLearnsOrdinaryPronounsOrContractions(pasted: String, edited: String) {
    let entry = WordDictionaryEntry(id: UUID(), text: "Zappt", createdAt: .distantPast)
    var learning = CorrectionLearning(), dictionary = [entry]
    #expect(learning.observe(corrections(from: pasted, to: edited), at: .now, dictionary: &dictionary) == nil)
    #expect(dictionary == [entry])
}

@Test
func revertingAPossessiveSoundSwapBlocksTheBareName() {
    let entry = WordDictionaryEntry(id: UUID(), text: "Qlappt", createdAt: .distantPast)
    var learning = CorrectionLearning(), dictionary = [entry]
    #expect(polish("Read Qlapt’s plan.", dictionary: dictionary) == "Read Qlappt’s plan.")
    _ = learning.observe(corrections(from: "Read Qlappt’s plan.", to: "Read Qlapt’s plan."), at: .now, dictionary: &dictionary)
    #expect(polish("Read Qlapt’s plan and Qlapt.", dictionary: dictionary, learning: learning) == "Read Qlapt’s plan and Qlapt.")
}
