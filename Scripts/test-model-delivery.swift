// Run from the repo root:
// swiftc -swift-version 6 WhisperMax/Core/SpeechModelPackage.swift Scripts/test-model-delivery.swift -o /tmp/test-model-delivery
// /tmp/test-model-delivery
import CryptoKit
import Foundation
import os

private final class FixtureProtocol: URLProtocol, @unchecked Sendable {
    struct Reply {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        var finish = true
        var onStart: @Sendable () -> Void = {}
    }
    struct Request: Equatable {
        let path: String
        let range: String?
    }
    private struct State {
        var replies: [Reply]
        var requests: [Request] = []
    }
    private static let state = OSAllocatedUnfairLock(initialState: State(replies: []))

    static func serve(_ replies: [Reply]) { state.withLock { $0 = State(replies: replies) } }
    static var requests: [Request] { state.withLock { $0.requests } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        precondition(url.host == "fixture.invalid")
        precondition(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
        let entry = Request(path: url.path, range: request.value(forHTTPHeaderField: "Range"))
        let reply = Self.state.withLock {
            $0.requests.append(entry)
            return $0.replies.isEmpty ? nil : $0.replies.removeFirst()
        }
        guard let reply else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        reply.onStart()
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !reply.body.isEmpty { client?.urlProtocol(self, didLoad: reply.body) }
        if reply.finish { client?.urlProtocolDidFinishLoading(self) }
    }

    override func stopLoading() {}
}

@main
struct ModelDeliveryTests {
    private typealias Pack = SpeechModelPackage
    private typealias Reply = FixtureProtocol.Reply
    private static let body = Data("abcdefgh".utf8)
    private static let tests: [(String, @Sendable (URL) async throws -> Void)] = [
        ("range accepted; ignored; invalid range restarts safely", ranges),
        ("short body resumes; wrong hash is discarded; offline Retry", recovery),
        ("low space and unwritable staging are recoverable", storage),
        ("cancel and relaunch retain finished files and exclude competing publishers", cancellation),
        ("a verified pack reopens offline; damaged public pack is replaced", reopen),
        ("a pack gaining a file downloads only that file", upgrade),
        ("an interrupted download from an older revision is reused", interruptedUpgrade),
        ("a new revision reuses verified files from its predecessor", revisionUpgrade),
    ]

    static func main() async throws {
        for (name, run) in tests {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("model-delivery-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            try await run(root)
            print("PASS: \(name)")
        }
    }

    private static func file(_ path: String, _ data: Data) -> Pack.File {
        .init(path: path, bytes: Int64(data.count), sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    private static func package(
        _ root: URL, revision: String? = nil,
        files: [Pack.File] = [file("Encoder.mlmodelc/weight.bin", body)], capacity: Int64 = 10_000_000
    ) -> Pack {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureProtocol.self]
        return Pack(directory: root, revision: revision, source: URL(string: "https://fixture.invalid/")!,
                    files: files, configuration: configuration, availableBytes: { _ in capacity })
    }

    private static func write(_ bytes: Data, to path: String, under root: URL) throws {
        let target = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: target)
    }

    private static func upgrade(_ root: URL) async throws {
        let version = root.appendingPathComponent("revision")
        let weights = file("Encoder.mlmodelc/weight.bin", body), extra = Data("tokenizer".utf8)
        FixtureProtocol.serve([Reply(body: body)])
        try await verifyInstall(package(version, files: [weights]), root: version)
        // The new file alone fits; the whole pack again would not.
        FixtureProtocol.serve([Reply(body: extra)])
        let url = try await package(version, files: [weights, file("tokenizer.json", extra)], capacity: Int64(extra.count))
            .install { _ in }
        precondition(FixtureProtocol.requests.map(\.path) == ["/tokenizer.json"])
        precondition(try! Data(contentsOf: url.appendingPathComponent("Encoder.mlmodelc/weight.bin")) == body)
    }

    private static func revisionUpgrade(_ root: URL) async throws {
        let weights = file("weights.bin", body)
        let vocab = Data("vocab".utf8), tokenizer = Data("tokenizer".utf8)
        let existing = [weights, file("vocab.json", vocab)]
        let previous = package(root, revision: "revision-a", files: existing)
        FixtureProtocol.serve([Reply(body: body), Reply(body: vocab)])
        let oldURL = try await previous.install { _ in }

        // A same-size file in another revision must still pass its hash check.
        try write(Data(repeating: 0, count: body.count), to: "revision-0/pack/weights.bin", under: root)
        let current = package(root, revision: "revision-b", files: existing + [file("tokenizer.json", tokenizer)],
                              capacity: Int64(tokenizer.count))
        FixtureProtocol.serve([Reply(body: tokenizer)])
        let newURL = try await current.install { _ in }
        precondition(FixtureProtocol.requests.map(\.path) == ["/tokenizer.json"])
        let oldVerified = try await previous.verifiedInstallation()
        let newVerified = try await current.verifiedInstallation()
        precondition(oldVerified == oldURL && newVerified == newURL && oldURL != newURL)
    }

    private static func interruptedUpgrade(_ root: URL) async throws {
        // The older revision verified its weights, then lost the connection before its next file.
        try write(body, to: "revision-a/staged-pack/weights.bin", under: root)
        let tokenizer = Data("tokenizer".utf8)
        let current = package(root, revision: "revision-b",
                              files: [file("weights.bin", body), file("tokenizer.json", tokenizer)],
                              capacity: Int64(tokenizer.count))
        FixtureProtocol.serve([Reply(body: tokenizer)])
        _ = try await current.install { _ in }
        precondition(FixtureProtocol.requests.map(\.path) == ["/tokenizer.json"])
    }

    private static func exists(_ path: String, under root: URL) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path)
    }

    private static let part = "partials/Encoder.mlmodelc/weight.bin"
    private static let installed = "pack/Encoder.mlmodelc/weight.bin"

    private static func expectFailure(_ failure: Pack.Failure, _ package: Pack) async throws {
        do {
            _ = try await package.install { _ in }
            preconditionFailure("Expected \(failure)")
        } catch let actual as Pack.Failure {
            precondition(actual == failure, "Expected \(failure), received \(actual)")
        }
    }

    private static func verifyInstall(_ pack: Pack, root: URL, expected: Data = body) async throws {
        let url = try await pack.install { _ in }
        let bytes = try Data(contentsOf: root.appendingPathComponent(installed))
        precondition(url.path == root.appendingPathComponent("pack").path && bytes == expected)
    }

    private static func ranges(_ root: URL) async throws {
        let prefix = body.prefix(3)
        let valid = Reply(status: 206, headers: ["Content-Range": "bytes 3-7/8", "Content-Length": "5"], body: body.suffix(5))
        let ignored = Reply(headers: ["Content-Length": "8"], body: body)
        let invalid = Reply(status: 206, headers: ["Content-Range": "bytes 2-7/8", "Content-Length": "6"], body: Data("xxxxxx".utf8))
        let wrongLength = Reply(status: 206, headers: ["Content-Range": "bytes 3-7/8", "Content-Length": "4"], body: Data("xxxx".utf8))
        for (index, replies) in [[valid], [ignored], [invalid, ignored], [wrongLength, ignored], [Reply(status: 416), ignored]].enumerated() {
            let folder = root.appendingPathComponent("revision-\(index)")
            try write(prefix, to: part, under: folder)
            FixtureProtocol.serve(replies)
            try await verifyInstall(package(folder), root: folder)
            precondition(FixtureProtocol.requests.map(\.range) == (replies.count == 1 ? ["bytes=3-"] : ["bytes=3-", nil]))
        }
    }

    private static func recovery(_ root: URL) async throws {
        let pack = package(root)
        FixtureProtocol.serve([])
        try await expectFailure(.interrupted, pack)
        precondition(!exists("pack", under: root))
        FixtureProtocol.serve([Reply(body: body.prefix(3))])
        try await expectFailure(.interrupted, pack)
        let kept = try Data(contentsOf: root.appendingPathComponent(part))
        precondition(kept == body.prefix(3) && !exists("pack", under: root))

        FixtureProtocol.serve([Reply(status: 206, headers: ["Content-Range": "bytes 3-7/8"], body: Data("xxxxx".utf8))])
        try await expectFailure(.integrity, pack)
        precondition(FixtureProtocol.requests.map(\.range) == ["bytes=3-"])
        precondition(!exists(part, under: root) && !exists("pack", under: root))

        FixtureProtocol.serve([Reply(body: body)])
        try await verifyInstall(pack, root: root)
        precondition(FixtureProtocol.requests.map(\.range) == [nil])
    }

    private static func storage(_ root: URL) async throws {
        // An existing prefix counts toward the space needed to finish the download.
        try write(body.prefix(3), to: part, under: root)
        FixtureProtocol.serve([])
        try await expectFailure(.notEnoughSpace, package(root, capacity: 4))
        precondition(FixtureProtocol.requests.isEmpty && exists(part, under: root))
        let obstruction = root.appendingPathComponent("staged-pack")
        try FileManager.default.removeItem(at: obstruction)
        try Data().write(to: obstruction)
        try await expectFailure(.storage, package(root))
        precondition(FixtureProtocol.requests.isEmpty && exists(part, under: root))
        try FileManager.default.removeItem(at: obstruction)
        FixtureProtocol.serve([Reply(status: 206, headers: ["Content-Range": "bytes 3-7/8"], body: body.suffix(5))])
        try await verifyInstall(package(root, capacity: 5), root: root)

        let writeFailure = root.appendingPathComponent("write-failure")
        let partial = writeFailure.appendingPathComponent(part)
        FixtureProtocol.serve([Reply(body: body, onStart: {
            try! FileManager.default.createDirectory(at: partial, withIntermediateDirectories: false)
        })])
        try await expectFailure(.storage, package(writeFailure))
        precondition(FixtureProtocol.requests.count == 1 && !exists("pack", under: writeFailure))
        try FileManager.default.removeItem(at: partial)
        FixtureProtocol.serve([Reply(body: body)])
        try await verifyInstall(package(writeFailure), root: writeFailure)
    }

    private static func cancellation(_ root: URL) async throws {
        let notice = Data("fixture notice".utf8)
        let weights = Data(repeating: 0x42, count: 1_200_000)
        let prefix = weights.prefix(600_000)
        let files = [file("NOTICE", notice), file("Encoder.mlmodelc/weight.bin", weights)]
        let package = package(root, files: files)
        FixtureProtocol.serve([Reply(body: notice), Reply(headers: ["Content-Length": "1200000"], body: prefix, finish: false)])
        let task = Task { try await package.install { _ in } }
        let partial = root.appendingPathComponent(part)
        let deadline = ContinuousClock.now + .seconds(5)
        while (try? Data(contentsOf: partial).count) != prefix.count {
            precondition(ContinuousClock.now < deadline, "Partial bytes did not reach disk (\(FixtureProtocol.requests))")
            try await Task.sleep(for: .milliseconds(10))
        }
        try await expectFailure(.busy, self.package(root, files: files))
        precondition(!exists("pack", under: root))
        task.cancel()
        do {
            _ = try await task.value
            preconditionFailure("Expected cancellation")
        } catch is CancellationError {}
        precondition(FixtureProtocol.requests.map(\.path) == ["/NOTICE", "/Encoder.mlmodelc/weight.bin"])

        FixtureProtocol.serve([Reply(status: 206, headers: ["Content-Range": "bytes 600000-1199999/1200000"], body: weights.suffix(600_000))])
        try await verifyInstall(self.package(root, files: files), root: root, expected: weights)
        let publishedNotice = try Data(contentsOf: root.appendingPathComponent("pack/NOTICE"))
        precondition(publishedNotice == notice && FixtureProtocol.requests.map(\.range) == ["bytes=600000-"])
    }

    private static func reopen(_ root: URL) async throws {
        let version = root.appendingPathComponent("new-revision")
        let legacy = "old-model/weights"
        let original = Data("legacy pack sentinel".utf8)
        try write(original, to: legacy, under: root)
        try write(original, to: "staged-pack/Encoder.mlmodelc/unlisted.bin", under: version)
        FixtureProtocol.serve([Reply(body: body)])
        try await verifyInstall(package(version), root: version)
        precondition(!exists("pack/Encoder.mlmodelc/unlisted.bin", under: version))
        FixtureProtocol.serve([])
        let installedURL = try await package(version).verifiedInstallation()
        precondition(installedURL != nil)
        let quickURL = try await package(version).verifiedInstallation(quick: true)
        precondition(quickURL == installedURL)
        let lock = open(version.appendingPathComponent("delivery.lock").path, O_RDWR)
        precondition(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
        try await verifyInstall(package(version), root: version)
        close(lock)
        precondition(FixtureProtocol.requests.isEmpty)

        try write(original, to: "pack/Encoder.mlmodelc/unlisted.bin", under: version)
        let unexpected = try await package(version).verifiedInstallation()
        precondition(unexpected == nil)
        try FileManager.default.removeItem(at: version.appendingPathComponent("pack/Encoder.mlmodelc/unlisted.bin"))
        try write(Data(repeating: 0, count: body.count), to: installed, under: version)
        let corruptURL = try await package(version).verifiedInstallation(quick: true)
        precondition(corruptURL == nil)
        FixtureProtocol.serve([Reply(body: body)])
        try await verifyInstall(package(version), root: version)

        // A missing file is a pack to repair, not a storage error.
        try FileManager.default.removeItem(at: version.appendingPathComponent(installed))
        let missingURL = try await package(version).verifiedInstallation(quick: true)
        precondition(missingURL == nil)
        FixtureProtocol.serve([Reply(body: body)])
        try await verifyInstall(package(version), root: version)

        // Bytes changed in place with the date put back still fail the quick check: the change time moved.
        let weightsURL = version.appendingPathComponent(installed)
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000) // whole seconds survive setAttributes
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: weightsURL.path)
        let stamped = try await package(version).verifiedInstallation() // records the stamp
        precondition(stamped != nil)
        let handle = try FileHandle(forWritingTo: weightsURL)
        try handle.write(contentsOf: Data(repeating: 0, count: body.count))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: weightsURL.path)
        let trustedURL = try await package(version).verifiedInstallation(quick: true)
        precondition(trustedURL == nil)
        FixtureProtocol.serve([Reply(body: body)])
        try await verifyInstall(package(version), root: version)
        let repairedURL = try await package(version).verifiedInstallation()
        precondition(repairedURL != nil)
        let legacyBytes = try Data(contentsOf: root.appendingPathComponent(legacy))
        precondition(FixtureProtocol.requests.map(\.range) == [nil] && legacyBytes == original)
    }
}
