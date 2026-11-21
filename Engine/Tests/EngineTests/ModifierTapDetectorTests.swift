import Engine
import Testing

@Test(arguments: ShortcutModifier.allCases)
func modifierDoubleTapStartsAndOneTapStops(_ key: ShortcutModifier) {
    var detector = ModifierTapDetector(modifier: key)
    #expect(detector.modifiersChanged(to: [key], key: key, at: 0, recording: false) == nil)
    #expect(detector.modifiersChanged(to: [], key: key, at: 0.1, recording: false) == nil)
    #expect(detector.modifiersChanged(to: [key], key: key, at: 0.2, recording: false) == nil)
    #expect(detector.modifiersChanged(to: [], key: key, at: 0.3, recording: false) == .start)
    #expect(detector.modifiersChanged(to: [key], key: key, at: 0.4, recording: true) == nil)
    #expect(detector.modifiersChanged(to: [], key: key, at: 0.5, recording: true) == .stop)
    #expect(detector.modifiersChanged(to: [key], key: key, at: 0.6, recording: false) == nil)
    #expect(detector.modifiersChanged(to: [], key: key, at: 0.7, recording: false) == nil)
}

@Test(arguments: ["hold", "keyDown", "mouseDown", "anotherModifier", "bothSides"])
func interruptionsBreakATapAndItsDoubleTapSequence(_ interruption: String) {
    var detector = ModifierTapDetector(modifier: .option)
    #expect(detector.modifiersChanged(to: [.option], key: .option, at: 0, recording: false) == nil)
    #expect(detector.modifiersChanged(to: [], key: .option, at: 0.05, recording: false) == nil)
    #expect(detector.modifiersChanged(to: [.option], key: .option, at: 0.1, recording: true) == nil)

    switch interruption {
    case "keyDown", "mouseDown":
        detector.otherInputOccurred()
    case "anotherModifier":
        #expect(detector.modifiersChanged(to: [.option, .shift], key: .shift, at: 0.15, recording: true) == nil)
        #expect(detector.modifiersChanged(to: [.option], key: .shift, at: 0.2, recording: true) == nil)
    case "bothSides":
        #expect(detector.modifiersChanged(to: [.option], key: .option, at: 0.15, recording: true) == nil)
        #expect(detector.modifiersChanged(to: [.option], key: .option, at: 0.2, recording: true) == nil)
    default:
        break
    }

    let release = interruption == "hold" ? 0.55 : 0.25
    #expect(detector.modifiersChanged(to: [], key: .option, at: release, recording: true) == nil)
    #expect(detector.modifiersChanged(to: [.option], key: .option, at: release + 0.02, recording: false) == nil)
    #expect(detector.modifiersChanged(to: [], key: .option, at: release + 0.05, recording: false) == nil)
}

@Test func lateSecondTapStartsANewWindowForTheIndicator() {
    var detector = ModifierTapDetector(modifier: .option)
    _ = detector.modifiersChanged(to: [.option], key: .option, at: 10, recording: false)
    _ = detector.modifiersChanged(to: [], key: .option, at: 10.1, recording: false)
    #expect(detector.pendingTapDeadline == 10.1 + 0.35)
    _ = detector.modifiersChanged(to: [.option], key: .option, at: 10.4, recording: false)
    #expect(detector.modifiersChanged(to: [], key: .option, at: 10.5, recording: false) == nil)
    #expect(detector.pendingTapDeadline == 10.5 + 0.35)
    detector.otherInputOccurred()
    #expect(detector.pendingTapDeadline == nil)
}
