import Engine
import Foundation

final class WordDictionaryStore {
    struct State: Codable {
        var entries: [WordDictionaryEntry] = []
        var learning = CorrectionLearning()
    }

    private let directory: URL
    private var dictionaryURL: URL { directory.appendingPathComponent(ModelLocator.wordDictionaryFileURL.lastPathComponent) }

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

    func load() throws -> State {
        do { return try decoder.decode(State.self, from: Data(contentsOf: dictionaryURL)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return State() }
    }

    func save(_ state: State, writeOptions: Data.WritingOptions = .atomic) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try encoder.encode(state)
        _ = try decoder.decode(State.self, from: data)
        try data.write(to: dictionaryURL, options: writeOptions)
    }
}
