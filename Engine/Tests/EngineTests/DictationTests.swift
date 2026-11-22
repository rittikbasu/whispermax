import Engine
import Foundation
import Testing

@Test @MainActor
func runsDictationAfterStop() async throws {
    let stop = StopSignal()
    let audio: [Float] = [0.25, -0.5]
    let (started, start) = AsyncStream<Void>.makeStream()
    var events: [String] = []
    let dictation = Dictation<Int>(
        record: { signal in
            events.append("record")
            start.yield()
            await signal.wait()
            events.append("stopped")
            return audio
        },
        transcribe: { samples in
            #expect(samples == audio)
            events.append("transcribe")
            return "raw"
        },
        polish: { raw in
            #expect(raw == "raw")
            events.append("polish")
            return "polished"
        },
        insert: { text in
            #expect(text == "polished")
            events.append("insert")
            return 42
        },
        save: { samples, raw, text, insertion in
            #expect(samples == audio)
            #expect(raw == "raw")
            #expect(text == "polished")
            #expect(insertion == 42)
            events.append("save")
        }
    )

    let task = Task { try await dictation.run(until: stop) }
    var starts = started.makeAsyncIterator()
    _ = await starts.next()
    #expect(events == ["record"])
    let beforeStop = ContinuousClock.now
    stop.fire()
    let firstStop = try #require(stop.firedAt)
    #expect(firstStop >= beforeStop && firstStop <= ContinuousClock.now)
    #expect(try await task.value == 42)
    stop.fire()
    #expect(stop.firedAt == firstStop)
    #expect(events == ["record", "stopped", "transcribe", "polish", "insert", "save"])
}

@Test @MainActor
func savesEmptyPolishedTranscriptWithoutInserting() async throws {
    let audio: [Float] = [0.25]
    var saved = false
    let dictation = Dictation<Int>(
        record: { _ in audio },
        transcribe: { _ in "raw" },
        polish: { _ in "" },
        insert: { _ in Issue.record("Unexpected insertion"); return 0 },
        save: { samples, raw, text, insertion in
            #expect(samples == audio)
            #expect(raw == "raw")
            #expect(text.isEmpty)
            #expect(insertion == nil)
            saved = true
        }
    )

    #expect(try await dictation.run(until: StopSignal()) == nil)
    #expect(saved)
}

@Test @MainActor
func cancelsWhileWaitingForStop() async {
    let (started, start) = AsyncStream<Void>.makeStream()
    let dictation = Dictation<Int>(
        record: { stop in
            start.yield()
            await stop.wait()
            return [0.25]
        },
        transcribe: { _ in Issue.record("Unexpected transcription"); return "" },
        polish: { $0 },
        insert: { _ in Issue.record("Unexpected insertion"); return 0 },
        save: { _, _, _, _ in Issue.record("Unexpected save") }
    )

    let task = Task { try await dictation.run(until: StopSignal()) }
    var starts = started.makeAsyncIterator()
    _ = await starts.next()
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
}

@Test @MainActor
func cancelsWhileTranscribing() async {
    let (started, start) = AsyncStream<Void>.makeStream()
    let transcription = AsyncStream<Void>.makeStream()
    let dictation = Dictation<Int>(
        record: { _ in [0.25] },
        transcribe: { _ in
            var steps = transcription.stream.makeAsyncIterator()
            start.yield()
            _ = await steps.next()
            return "raw"
        },
        polish: { $0 },
        insert: { _ in Issue.record("Unexpected insertion"); return 0 },
        save: { _, _, _, _ in Issue.record("Unexpected save") }
    )

    let task = Task { try await dictation.run(until: StopSignal()) }
    var starts = started.makeAsyncIterator()
    _ = await starts.next()
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
}

@Test @MainActor
func savesCompletedDictationOnceWhenInsertionFails() async {
    let error = CocoaError(.fileWriteUnknown)
    var inserts = 0, saves = 0
    let dictation = Dictation<Int>(
        record: { _ in [0.25] },
        transcribe: { _ in "raw" },
        polish: { _ in "Finished." },
        insert: { _ in inserts += 1; throw error },
        save: { samples, raw, text, insertion in
            #expect(samples == [0.25] && raw == "raw" && text == "Finished." && insertion == nil)
            saves += 1
        }
    )
    await #expect(throws: error) { try await dictation.run(until: StopSignal()) }
    #expect(inserts == 1 && saves == 1)
}

@Test @MainActor
func doesNotSaveWhenInsertionIsCancelledBeforePosting() async {
    let dictation = Dictation<Int>(
        record: { _ in [0.25] },
        transcribe: { _ in "Finished." },
        polish: { $0 },
        insert: { _ in throw CancellationError() },
        save: { _, _, _, _ in Issue.record("Unexpected save") }
    )
    await #expect(throws: CancellationError.self) { try await dictation.run(until: StopSignal()) }
}

@Test @MainActor
func offersCompletedCaptureForRecoveryAndPropagatesRecognitionError() async {
    let error = CocoaError(.fileReadUnknown)
    var captures: [[Float]] = []
    let dictation = Dictation<Int>(
        record: { _ in [0.25] },
        transcribe: { _ in throw error },
        polish: { $0 },
        insert: { _ in Issue.record("Unexpected insertion"); return 0 },
        save: { _, _, _, _ in Issue.record("Unexpected save") },
        recognitionFailed: { captures.append($0) }
    )

    await #expect(throws: error) { try await dictation.run(until: StopSignal()) }
    #expect(captures == [[0.25]])
}

@Test @MainActor
func doesNotOfferEmptyCaptureOrCancelledRecognitionForRecovery() async {
    for audio: [Float] in [[], [0.25]] {
        for cancelled in [false, true] where audio.isEmpty || cancelled {
            let dictation = Dictation<Int>(
                record: { _ in audio },
                transcribe: { _ in
                    if cancelled { withUnsafeCurrentTask { $0?.cancel() } }
                    throw CocoaError(.fileReadUnknown)
                },
                polish: { Issue.record("Unexpected polish"); return $0 },
                insert: { _ in Issue.record("Unexpected insertion"); return 0 },
                save: { _, _, _, _ in Issue.record("Unexpected save") },
                recognitionFailed: { _ in Issue.record("Unexpected recovery") }
            )
            let task = Task { try await dictation.run(until: StopSignal()) }
            if cancelled { await #expect(throws: CancellationError.self) { try await task.value } }
            else { await #expect(throws: CocoaError(.fileReadUnknown)) { try await task.value } }
        }
    }
}

@Test @MainActor
func waitReturnsWhenAlreadyFired() async {
    let stop = StopSignal()
    stop.fire()
    await stop.wait()
    #expect(!Task.isCancelled)
}
