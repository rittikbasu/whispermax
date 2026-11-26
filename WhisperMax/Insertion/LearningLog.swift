import Foundation

struct LearningLog {
    enum Watch: String { case started, disabled, noField, unreadable, selection, spanMissing }

    let directory: URL?
    let bundleID: String?
    let role: String?
    private let time = Date.now.ISO8601Format()

    func append(_ watch: Watch, details: [String: Any] = [:]) {
        guard let directory else { return }
        var entry = details
        entry["time"] = time
        entry["bundleID"] = bundleID
        entry["role"] = role
        entry["watch"] = watch.rawValue
        guard var line = try? JSONSerialization.data(withJSONObject: entry, options: .sortedKeys) else { return }
        line.append(0x0A)

        let url = directory.appendingPathComponent("learning-log.jsonl")
        let exists = FileManager.default.fileExists(atPath: url.path)
        guard let contents = exists ? try? Data(contentsOf: url) : Data() else { return }
        let start = contents.split(separator: 0x0A).suffix(1_999).first?.startIndex ?? contents.startIndex
        try? (contents[start...] + line).write(to: url, options: .atomic)
    }
}
