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
        if !FileManager.default.fileExists(atPath: url.path) {
            try? line.write(to: url, options: .atomic)
        } else if let contents = try? Data(contentsOf: url) {
            let lines = contents.split(separator: 0x0A)
            if lines.count >= 2_000 {
                var capped = Data(contents[lines[lines.count - 1_999].startIndex...])
                capped.append(line)
                try? capped.write(to: url, options: .atomic)
            } else if let file = try? FileHandle(forWritingTo: url) {
                defer { try? file.close() }
                if (try? file.seekToEnd()) != nil { try? file.write(contentsOf: line) }
            }
        }
    }
}
