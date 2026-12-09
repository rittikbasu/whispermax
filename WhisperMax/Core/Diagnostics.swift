import Foundation
import Darwin

final class Diagnostics: Sendable {
    typealias Fields = [String: (any Sendable)?]

    /// The app's own memory as Activity Monitor shows it. Excludes the model file, which macOS pages in and out.
    static var footprintMB: Int? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : nil
    }

    /// Swap in use across the Mac. High values mean macOS is evicting memory, including the model, so slowness may not be ours.
    static var systemSwapMB: Int? {
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        return sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 ? Int(swap.xsu_used / 1_048_576) : nil
    }

    private static let cap = 5 * 1024 * 1024
    private static let timestamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let metadata: [String: String] = {
        let info = Bundle.main.infoDictionary
        var size = 0
        var chip = "Unknown"
        if sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 {
            var bytes = [UInt8](repeating: 0, count: size)
            if sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0 {
                chip = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
        }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return [
            "version": info?["CFBundleShortVersionString"] as? String ?? "Unknown",
            "build": info?["CFBundleVersion"] as? String ?? "Unknown",
            "os": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "chip": chip, "model": "cohere-transcribe-nano", "modelRevision": SpeechModelPackage.nanoRevision,
        ]
    }()

    private let queue = DispatchQueue(label: "com.whispermax.diagnostics", qos: .utility)
    private let file: URL

    init(directory: URL) { file = directory.appendingPathComponent("diagnostics.jsonl") }

    func record(_ event: String, id: UUID? = nil, _ fields: Fields = [:], at time: Date = .now) {
        queue.async {
            var row = fields.mapValues { $0.map { $0 as Any } ?? NSNull() }
            row["time"] = time.formatted(Self.timestamp)
            row["event"] = event
            row["dictationID"] = id.map { $0.uuidString as Any } ?? NSNull()
            if event == "launch" { row.merge(Self.metadata) { _, new in new } }
            guard var line = try? JSONSerialization.data(withJSONObject: row, options: .sortedKeys),
                  line.count < Self.cap / 2 else { return }
            line.append(0x0A)
            try? self.append(line)
        }
    }

    func failure(_ stage: String, _ operation: String, _ appCase: String, id: UUID? = nil,
                 error: Error? = nil, safeDescription: String? = nil, recordingSaved: Bool = false) {
        let underlying = error.map { $0 as NSError }
        record("failure", id: id, [
            "stage": stage, "operation": operation, "appCase": appCase,
            "domain": underlying?.domain, "code": underlying?.code,
            "safeDescription": safeDescription, "recordingSaved": recordingSaved,
        ])
    }

    private func append(_ line: Data) throws {
        guard FileManager.default.fileExists(atPath: file.path) else {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try line.write(to: file, options: .atomic)
            return
        }
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        if size + UInt64(line.count) <= Self.cap {
            try handle.write(contentsOf: line)
        } else {
            try handle.seek(toOffset: size - UInt64(Self.cap / 2 - line.count))
            let tail = try handle.readToEnd() ?? Data()
            var kept = tail.firstIndex(of: 0x0A).map { Data(tail.dropFirst($0 + 1)) } ?? Data()
            kept.append(line)
            try kept.write(to: file, options: .atomic)
        }
    }

    func drain() async {
        await withCheckedContinuation { result in queue.async { result.resume() } }
    }

    enum Export {
        case rows(String), empty, unreadable
    }

    func export(now: Date = .now) async -> Export {
        await withCheckedContinuation { result in
            queue.async {
                let start = now.addingTimeInterval(-86_400).formatted(Self.timestamp)
                let end = now.formatted(Self.timestamp)
                let header = Self.metadata.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
                let window = "WhisperMax diagnostics: app names and timings, never what was said.\n\(header)\nRequested window (last 24 hours): \(start) to \(end)"
                do {
                    let content = try String(contentsOf: self.file, encoding: .utf8)
                    var first: String?, last: String?
                    var lines: [Substring] = []
                    for line in content.split(separator: "\n") {
                        guard let row = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                              let time = row["time"] as? String else { throw CocoaError(.fileReadCorruptFile) }
                        first = min(first ?? time, time)
                        last = max(last ?? time, time)
                        if start <= time, time <= end { lines.append(line) }
                    }
                    guard let first, let last, !lines.isEmpty else { result.resume(returning: .empty); return }
                    result.resume(returning: .rows("\(window)\nFirst available: \(first)\nLast available: \(last)\nRows: \(lines.count)\n\n"
                                  + lines.joined(separator: "\n") + "\n"))
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                    result.resume(returning: .empty)
                } catch {
                    result.resume(returning: .unreadable)
                }
            }
        }
    }
}
