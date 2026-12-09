import CryptoKit
import Darwin
import Foundation
import os

actor SpeechModelPackage {
    struct File: Decodable, Sendable {
        let path: String
        let bytes: Int64
        let sha256: String
    }

    struct Progress: Equatable, Sendable {
        let received: Int64
        let total: Int64
    }

    enum Failure: LocalizedError {
        case serverResponse, invalidRange, interrupted, integrity, storage, notEnoughSpace, busy, inventory

        var errorDescription: String? {
            switch self {
            case .serverResponse, .invalidRange: "The speech model download is unavailable. Try again."
            case .interrupted: "The model download was interrupted. Check your internet connection."
            case .integrity: "The downloaded model didn’t pass verification. Try again."
            case .storage: "Couldn’t save the speech model. Check your disk and try again."
            case .notEnoughSpace: "There isn’t enough disk space for the speech model. Free some space and try again."
            case .busy: "Another copy of WhisperMax is downloading the speech model. Try again when it’s done."
            case .inventory: "The speech model could not be prepared. Try again."
            }
        }
    }

    private let directory: URL
    private let revisionRoot: URL?
    private let source: URL
    private let files: [File]
    private let total: Int64
    private let configuration: URLSessionConfiguration
    private let availableBytes: @Sendable (URL) throws -> Int64?
    private let manager = FileManager.default

    init(
        directory: URL, revision: String? = nil, source: URL, files: [File],
        configuration: URLSessionConfiguration = .ephemeral,
        availableBytes: @escaping @Sendable (URL) throws -> Int64? = {
            try $0.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity.map(Int64.init)
        }
    ) {
        self.directory = revision.map { directory.appendingPathComponent($0, isDirectory: true) } ?? directory
        self.revisionRoot = revision == nil ? nil : directory
        self.source = source
        self.files = files
        self.total = files.reduce(0) { $0 + $1.bytes }
        self.configuration = configuration
        self.availableBytes = availableBytes
    }

    static func nanoPack(in deliveryDirectory: URL) throws -> SpeechModelPackage {
        try bundledPack(in: deliveryDirectory, repository: "rittikb/cohere-transcribe-nano-metal",
                        revision: "45c51eda8f0392acba1f3c0859a14983bc7a3aaf",
                        inventory: "NanoPublicFiles", fileCount: 4, bytes: 887_853_565)
    }

    private static func bundledPack(
        in deliveryDirectory: URL, repository: String, revision: String, inventory name: String,
        fileCount: Int, bytes: Int64
    ) throws -> SpeechModelPackage {
        guard let inventory = Bundle.main.url(forResource: name, withExtension: "json") else {
            throw Failure.inventory
        }
        let files = try JSONDecoder().decode([File].self, from: Data(contentsOf: inventory))
        guard files.count == fileCount, files.reduce(0, { $0 + $1.bytes }) == bytes else {
            throw Failure.inventory
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        return SpeechModelPackage(
            directory: deliveryDirectory, revision: revision,
            source: URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/")!,
            files: files,
            configuration: configuration
        )
    }

    private var installation: URL { directory.appendingPathComponent("pack", isDirectory: true) }
    private var staging: URL { directory.appendingPathComponent("staged-pack", isDirectory: true) }
    private var partials: URL { directory.appendingPathComponent("partials", isDirectory: true) }

    // Walk only expected directories. Never follow an unexpected link or leave the staging tree.
    private func checkContents(of root: URL, pruning: Bool) throws -> Bool {
        let leaves = Set(files.map(\.path))
        func check(_ folder: URL, prefix: String) throws -> Bool {
            for name in try manager.contentsOfDirectory(atPath: folder.path) {
                let path = prefix + name
                let child = folder.appendingPathComponent(name)
                if leaves.contains(path), try itemType(at: child) == .typeRegular { continue }
                if leaves.contains(where: { $0.hasPrefix(path + "/") }), try itemType(at: child) == .typeDirectory {
                    if try !check(child, prefix: path + "/") { return false }
                } else if pruning {
                    try manager.removeItem(at: child)
                } else { return false }
            }
            return true
        }
        return try check(root, prefix: "")
    }

    /// `quick` trusts files whose size, date and file number match the last full check; repair always hashes.
    func verifiedInstallation(quick: Bool = false) throws -> URL? {
        guard try itemType(at: directory.deletingLastPathComponent()) == .typeDirectory,
              try itemType(at: directory) == .typeDirectory,
              try itemType(at: installation) == .typeDirectory,
              try checkContents(of: installation, pruning: false) else { return nil }
        var stamps: [String: [Int64]] = [:]
        for file in files {
            // A missing file means the pack needs repair, not that storage failed.
            guard let url = try fileURL(file, in: installation, createParents: false),
                  let stamp = stamp(at: url) else { return nil }
            stamps[file.path] = stamp
        }
        let current = Stamp(inventory: inventoryDigest, files: stamps)
        if quick, let data = try? Data(contentsOf: stampURL),
           (try? JSONDecoder().decode(Stamp.self, from: data)) == current { return installation }
        for file in files {
            guard let url = try fileURL(file, in: installation, createParents: false),
                  try matches(file, at: url) else { return nil }
        }
        try? JSONEncoder().encode(current).write(to: stampURL, options: .atomic)
        return installation
    }

    // Beside the pack, which must hold only its own files.
    private var stampURL: URL { directory.appendingPathComponent("verified.json") }

    private struct Stamp: Codable, Equatable {
        let inventory: String
        let files: [String: [Int64]]
    }

    // The quick check is only valid for this exact file list.
    private var inventoryDigest: String {
        let listing = files.map { "\($0.path)\u{0}\($0.bytes)\u{0}\($0.sha256)" }.joined(separator: "\n")
        return SHA256.hash(data: Data(listing.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // Change time moves on any write or attribute change and can't be set back, unlike the modification date.
    private func stamp(at url: URL) -> [Int64]? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return [Int64(info.st_size), Int64(info.st_dev), Int64(bitPattern: UInt64(info.st_ino)),
                Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec),
                Int64(info.st_ctimespec.tv_sec), Int64(info.st_ctimespec.tv_nsec)]
    }

    func install(progress: @escaping @Sendable (Progress) -> Void) async throws -> URL {
        do {
            if let installed = try verifiedInstallation() { return installed }
            try ensureDirectory(directory.deletingLastPathComponent(), createParents: true)
            try ensureDirectory(directory)
            let lock = try acquireLock()
            defer { close(lock) }

            if let installed = try verifiedInstallation() { return installed }

            try ensureDirectory(staging)
            _ = try checkContents(of: staging, pruning: true)
            try ensureDirectory(partials)
            let previous = previousInstallations()
            var verifiedBytes: Int64 = 0
            var remainingBytes: Int64 = 0
            var pending: [(File, URL, URL, Int64)] = []
            for file in files {
                try Task.checkCancellation()
                let final = try fileURL(file, in: staging, createParents: true)!
                if try matches(file, at: final) {
                    verifiedBytes += file.bytes
                    continue
                }
                // A pack gaining a file keeps the ones it has: clone them (no new space on APFS) instead of downloading.
                if try itemType(at: installation) == .typeDirectory,
                   let current = try fileURL(file, in: installation, createParents: false), try matches(file, at: current) {
                    if try itemType(at: final) != nil { try manager.removeItem(at: final) }
                    try manager.copyItem(at: current, to: final)
                    verifiedBytes += file.bytes
                    continue
                }
                if try stageFromPreviousRevision(file, at: final, previous: previous) {
                    verifiedBytes += file.bytes
                    continue
                }
                let partial = try fileURL(file, in: partials, createParents: true)!
                var offset = try size(at: partial) ?? 0
                if offset == file.bytes, try matches(file, at: partial) {
                    try moveVerifiedFile(from: partial, to: final)
                    verifiedBytes += file.bytes
                    continue
                }
                if offset >= file.bytes {
                    try manager.removeItem(at: partial)
                    offset = 0
                }
                remainingBytes += file.bytes - offset
                pending.append((file, final, partial, offset))
            }
            if let available = try availableBytes(directory), available < remainingBytes {
                throw Failure.notEnoughSpace
            }

            let total = self.total
            for (file, final, partial, offset) in pending {
                try Task.checkCancellation()
                let completed = verifiedBytes
                let report: @Sendable (Int64) -> Void = { progress(.init(received: completed + $0, total: total)) }
                let url = source.appendingPathComponent(file.path)
                do {
                    try await transfer(file, from: url, to: partial, offset: offset, progress: report)
                } catch Failure.invalidRange where offset > 0 {
                    // An unusable range response never reaches disk. Retry this file from zero.
                    // The old prefix stays available until a valid full response can replace it.
                    try await transfer(file, from: url, to: partial, offset: 0, progress: report)
                }
                guard try matches(file, at: partial) else {
                    try manager.removeItem(at: partial)
                    throw Failure.integrity
                }
                try moveVerifiedFile(from: partial, to: final)
                verifiedBytes += file.bytes
            }

            try Task.checkCancellation()
            // Both paths are on the same volume. Repair by swapping only this revision's
            // app-owned destination; a previously verified pack is never replaced.
            try? manager.removeItem(at: stampURL) // the next launch checks the new files in full
            let replacing = try itemType(at: installation) != nil
            let flags = UInt32(replacing ? RENAME_SWAP : RENAME_EXCL)
            guard renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, installation.path, flags) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if replacing { try? manager.removeItem(at: staging) }
            try? manager.removeItem(at: partials)
            return installation
        } catch {
            try Task.checkCancellation()
            if let failure = error as? Failure { throw failure }
            if error is URLError { throw Failure.interrupted }
            throw Self.isOutOfSpace(error) ? Failure.notEnoughSpace : Failure.storage
        }
    }

    private func previousInstallations() -> [URL] {
        guard let revisionRoot, let revisions = try? manager.contentsOfDirectory(atPath: revisionRoot.path)
        else { return [] }
        return revisions.sorted().compactMap { name in
            guard name != directory.lastPathComponent else { return nil }
            let revision = revisionRoot.appendingPathComponent(name, isDirectory: true)
            guard (try? itemType(at: revision)) == .typeDirectory else { return nil }
            let pack = revision.appendingPathComponent("pack", isDirectory: true)
            return (try? itemType(at: pack)) == .typeDirectory ? pack : nil
        }
    }

    private func stageFromPreviousRevision(_ file: File, at final: URL, previous: [URL]) throws -> Bool {
        for pack in previous {
            try Task.checkCancellation()
            guard let cached = try? fileURL(file, in: pack, createParents: false),
                  (try? size(at: cached)) == file.bytes else { continue }
            if try itemType(at: final) != nil { try manager.removeItem(at: final) }
            do {
                // The copy is a clone on APFS. Verify the staged bytes in case the old pack is being repaired.
                try manager.copyItem(at: cached, to: final)
                if try matches(file, at: final) { return true }
            } catch {
                try Task.checkCancellation()
                if Self.isOutOfSpace(error) { throw error }
            }
            if try itemType(at: final) != nil { try manager.removeItem(at: final) }
        }
        return false
    }

    private func acquireLock() throws -> Int32 {
        let url = directory.appendingPathComponent("delivery.lock")
        let fd = open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK { throw Failure.busy }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return fd
    }

    private func itemType(at url: URL) throws -> FileAttributeType? {
        do {
            return try manager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    private func ensureDirectory(_ url: URL, createParents: Bool = false) throws {
        if try itemType(at: url) == nil {
            try manager.createDirectory(at: url, withIntermediateDirectories: createParents)
        }
        guard try itemType(at: url) == .typeDirectory else { throw Failure.storage }
    }

    private func fileURL(_ file: File, in root: URL, createParents: Bool) throws -> URL? {
        var directory = root
        let components = file.path.components(separatedBy: "/")
        for component in components.dropLast() {
            directory.appendPathComponent(component, isDirectory: true)
            if createParents { try ensureDirectory(directory) }
            else if try itemType(at: directory) != .typeDirectory { return nil }
        }
        return directory.appendingPathComponent(components.last!)
    }

    private func size(at url: URL) throws -> Int64? {
        guard let type = try itemType(at: url) else { return nil }
        guard type == .typeRegular else { throw Failure.storage }
        return try manager.attributesOfItem(atPath: url.path)[.size] as? Int64
    }

    private func matches(_ file: File, at url: URL) throws -> Bool {
        guard try itemType(at: url) == .typeRegular, try size(at: url) == file.bytes else { return false }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let block = try handle.read(upToCount: 1024 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            hash.update(data: block)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == file.sha256
    }

    private func moveVerifiedFile(from source: URL, to destination: URL) throws {
        // Only the staging tree is mutable here.
        if try itemType(at: destination) != nil { try manager.removeItem(at: destination) }
        try manager.moveItem(at: source, to: destination)
    }

    private func transfer(
        _ file: File, from url: URL, to partial: URL, offset: Int64, progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let transfer = ModelFileTransfer(partial: partial, size: file.bytes, offset: offset, progress: progress)
        try await transfer.run(url: url, configuration: configuration)
    }

    private static func isOutOfSpace(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == NSFileWriteOutOfSpaceError { return true }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOSPC) { return true }
        return (error.userInfo[NSUnderlyingErrorKey] as? Error).map(isOutOfSpace) ?? false
    }

}

// Each session uses its own serial delegate queue. All response and file state lives there
// once the request starts. Cancellation only touches the task via the lock.
private final class ModelFileTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private typealias Failure = SpeechModelPackage.Failure

    private struct RequestState {
        var task: URLSessionDataTask?
        var cancelled = false
    }
    private let request = OSAllocatedUnfairLock(initialState: RequestState())
    private let partial: URL
    private let size: Int64
    private let offset: Int64
    private let progress: @Sendable (Int64) -> Void
    private var completion: CheckedContinuation<Void, Error>?
    private var handle: FileHandle?
    private var received: Int64 = 0
    private var lastReport: Int64 = 0
    private var lastSync: Int64 = 0
    private var failure: Error?

    init(partial: URL, size: Int64, offset: Int64, progress: @escaping @Sendable (Int64) -> Void) {
        self.partial = partial
        self.size = size
        self.offset = offset
        self.progress = progress
    }

    func run(url: URL, configuration: URLSessionConfiguration) async throws {
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                var urlRequest = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                setHeaders(&urlRequest)
                request.withLock { [urlRequest] state in
                    let task = session.dataTask(with: urlRequest)
                    state.task = task
                    if state.cancelled { task.cancel() }
                    task.resume()
                }
            }
        } onCancel: {
            request.withLock {
                $0.cancelled = true
                $0.task?.cancel()
            }
        }
    }

    private func setHeaders(_ request: inout URLRequest) {
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard newRequest.url?.scheme == "https" else {
            failure = Failure.serverResponse
            completionHandler(nil)
            return
        }
        var redirected = newRequest
        setHeaders(&redirected)
        completionHandler(redirected)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            guard let response = response as? HTTPURLResponse, response.url?.scheme == "https",
                  (response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity") == "identity"
            else { throw Failure.serverResponse }

            let range = response.value(forHTTPHeaderField: "Content-Range")
            switch response.statusCode {
            case 200 where range == nil:
                received = 0 // The server may ignore Range; never append a complete response.
            case 206 where offset > 0 && range?.lowercased() == "bytes \(offset)-\(size - 1)/\(size)":
                received = offset
            case 200, 206, 416:
                throw offset > 0 ? Failure.invalidRange : Failure.serverResponse
            default:
                throw Failure.serverResponse
            }
            if let length = response.value(forHTTPHeaderField: "Content-Length"), Int64(length) != size - received {
                throw response.statusCode == 206 ? Failure.invalidRange : Failure.serverResponse
            }
            let file = try openPartial()
            handle = file
            if received == 0 { try file.truncate(atOffset: 0) }
            let end = try file.seekToEnd()
            guard end == UInt64(received) else { throw Failure.storage }
            lastSync = received
            lastReport = received
            progress(received)
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    private func openPartial() throws -> FileHandle {
        let fd = open(partial.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw Failure.storage
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil, let handle else { return }
        do {
            guard Int64(data.count) <= size - received else { throw Failure.serverResponse }
            try handle.write(contentsOf: data)
            received += Int64(data.count)
            if received - lastSync >= 8 * 1024 * 1024 {
                try handle.synchronize()
                lastSync = received
            }
            if received == size || received - lastReport >= 512 * 1024 {
                progress(received)
                lastReport = received
            }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        var result = failure ?? error
        if let handle {
            do { try handle.synchronize() } catch { result = result ?? error }
            do { try handle.close() } catch { result = result ?? error }
        }
        request.withLock { $0.task = nil }
        if let result { completion?.resume(throwing: result) }
        else if received != size { completion?.resume(throwing: Failure.interrupted) }
        else { completion?.resume() }
        completion = nil
    }
}
