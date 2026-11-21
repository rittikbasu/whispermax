import Foundation

@main
struct PolishInput {
    static func main() {
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let dictionary: [WordDictionaryEntry]
            if let path = CommandLine.arguments.dropFirst().first {
                dictionary = try decoder.decode([WordDictionaryEntry].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
            } else {
                dictionary = []
            }
            let texts = try decoder.decode([String].self, from: FileHandle.standardInput.readDataToEndOfFile())
            let polished = texts.map { polish($0, dictionary: dictionary) }
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(polished))
        } catch {
            exit(1)
        }
    }
}
