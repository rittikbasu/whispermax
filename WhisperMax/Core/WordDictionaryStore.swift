import Engine
import Foundation

final class WordDictionaryStore {
    struct State: Codable {
        var entries: [WordDictionaryEntry] = []
        var learning = CorrectionLearning()
    }

    private(set) var cleanupFailed = false
    private let directory: URL
    private var dictionaryURL: URL { directory.appendingPathComponent(ModelLocator.wordDictionaryFileURL.lastPathComponent) }
    private var learningURL: URL { directory.appendingPathComponent("learning.json") }

    init(directory: URL) {
        self.directory = directory
    }

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    func load(writeOptions: Data.WritingOptions = .atomic) throws -> State {
        let data = try dataIfPresent(at: dictionaryURL)
        if let data, let state = try? decoder.decode(State.self, from: data) {
            retryCleanup()
            return state
        }
        let entries = try data.map { try decoder.decode([WordDictionaryEntry].self, from: $0) } ?? []
        let learning = try dataIfPresent(at: learningURL).map { try decoder.decode(CorrectionLearning.self, from: $0) }
        let state = State(entries: entries, learning: learning ?? CorrectionLearning())
        if learning != nil { try save(state, writeOptions: writeOptions) }
        return state
    }

    func save(_ state: State, writeOptions: Data.WritingOptions = .atomic) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try encoder.encode(state)
        _ = try decoder.decode(State.self, from: data)
        try data.write(to: dictionaryURL, options: writeOptions)
        retryCleanup()
    }

    func retryCleanup() {
        do {
            try FileManager.default.removeItem(at: learningURL)
            cleanupFailed = false
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            cleanupFailed = false
        } catch {
            cleanupFailed = true
        }
    }

    private func dataIfPresent(at url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }
}
