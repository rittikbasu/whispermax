import Engine
import Foundation

final class WordDictionaryStore {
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

    func load() -> [WordDictionaryEntry] {
        do {
            let data = try Data(contentsOf: dictionaryURL)
            return try decoder.decode([WordDictionaryEntry].self, from: data)
        } catch {
            return []
        }
    }

    func save(_ entries: [WordDictionaryEntry]) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try encoder.encode(entries)
            try data.write(to: dictionaryURL, options: .atomic)
        } catch {
            NSLog("Failed to save word dictionary: \(error.localizedDescription)")
        }
    }

    func loadLearning() -> CorrectionLearning {
        guard let data = try? Data(contentsOf: learningURL),
              let state = try? decoder.decode(CorrectionLearning.self, from: data) else { return CorrectionLearning() }
        return state
    }

    func saveLearning(_ state: CorrectionLearning) {
        guard let data = try? encoder.encode(state) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: learningURL, options: .atomic)
    }
}
