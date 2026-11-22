@MainActor
public final class StopSignal {
    public private(set) var firedAt: ContinuousClock.Instant?
    private var continuation: CheckedContinuation<Void, Never>?

    public init() {}

    public func fire() {
        if firedAt == nil { firedAt = .now }
        continuation?.resume()
        continuation = nil
    }

    public func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if firedAt != nil || Task.isCancelled {
                    continuation.resume()
                } else {
                    self.continuation = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in self.fire() }
        }
    }
}

@MainActor
public struct Dictation<Insertion> {
    public var record: (StopSignal) async throws -> [Float]
    public var transcribe: ([Float]) async throws -> String
    public var polish: (String) -> String
    public var insert: (String) async throws -> Insertion
    public var save: (_ audio: [Float], _ raw: String, _ text: String, _ insertion: Insertion?) -> Void
    public var recognitionFailed: ([Float]) -> Void

    public init(
        record: @escaping (StopSignal) async throws -> [Float],
        transcribe: @escaping ([Float]) async throws -> String,
        polish: @escaping (String) -> String,
        insert: @escaping (String) async throws -> Insertion,
        save: @escaping (_ audio: [Float], _ raw: String, _ text: String, _ insertion: Insertion?) -> Void,
        recognitionFailed: @escaping ([Float]) -> Void = { _ in }
    ) {
        self.record = record
        self.transcribe = transcribe
        self.polish = polish
        self.insert = insert
        self.save = save
        self.recognitionFailed = recognitionFailed
    }

    public func run(until stop: StopSignal) async throws -> Insertion? {
        let audio = try await record(stop)
        try Task.checkCancellation()
        let raw: String
        do {
            raw = try await transcribe(audio)
        } catch {
            try Task.checkCancellation()
            if !(error is CancellationError), !audio.isEmpty { recognitionFailed(audio) }
            throw error
        }
        try Task.checkCancellation()
        let text = polish(raw)
        guard !text.isEmpty else {
            save(audio, raw, text, nil)
            return nil
        }

        let insertion: Insertion
        do {
            insertion = try await insert(text)
        } catch {
            if !(error is CancellationError) { save(audio, raw, text, nil) }
            throw error
        }
        save(audio, raw, text, insertion)
        return insertion
    }
}
