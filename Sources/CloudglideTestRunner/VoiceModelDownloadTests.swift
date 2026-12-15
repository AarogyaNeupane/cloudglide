import CryptoKit
import Foundation
import CloudglideProviders

enum VoiceModelDownloadTests {
    @MainActor
    static func runAll() async throws {
        try await downloadsOffTheMainThread()
        try await resumesPartialDownload()
        try await reusesCompletePartialFile()
        try await validatesResumedRanges()
        try await rejectsBadResponses()
        try await cancellationKeepsPartialFile()
        try await cancelledBeforeStartFinishes()
    }

    @MainActor
    private static func downloadsOffTheMainThread() async throws {
        let data = payload(32 << 20)
        let (directory, configuration) = try setUp(payload: data, chunkDelay: 0.0005)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = option(data)
        let progress = ProgressLog()

        var longestStall = 0.0
        var beats = 0
        var last = MonotonicTime.now()
        let heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000)
                let now = MonotonicTime.now()
                longestStall = max(longestStall, now - last)
                last = now
                beats += 1
            }
        }
        defer { heartbeat.cancel() }
        let url = try await VoiceModelDownloader.download(model, to: directory.appendingPathComponent(model.fileName),
                                                          configuration: configuration) { progress.record($0) }
        longestStall = max(longestStall, MonotonicTime.now() - last)

        try expectEqual(try Data(contentsOf: url), data)
        try expect(!FileManager.default.fileExists(atPath: url.appendingPathExtension("part").path))
        try expect(!progress.sawMainThread, "Progress must be reported off the main thread")
        try expect(progress.values.count > 10 && progress.values == progress.values.sorted(), "Progress must advance monotonically")
        try expect(beats > 20, "Main actor must keep running during the download (\(beats) beats)")
        try expect(longestStall < 0.25, "Main actor stalled for \(Int(longestStall * 1000)) ms during the download")
    }

    private static func resumesPartialDownload() async throws {
        let data = payload(4 << 20)
        let (directory, configuration) = try setUp(payload: data)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = option(data)
        let destination = directory.appendingPathComponent(model.fileName)
        try data.prefix(1_500_000).write(to: destination.appendingPathExtension("part"))

        try await withDeadline(30) {
            try await VoiceModelDownloader.download(model, to: destination, configuration: configuration) { _ in }
        }
        try expectEqual(try Data(contentsOf: destination), data)
        try expectEqual(StubModelProtocol.state.ranges, ["bytes=1500000-"])
        try expectEqual(StubModelProtocol.state.served, data.count - 1_500_000)
    }

    private static func reusesCompletePartialFile() async throws {
        let data = payload(1 << 20)
        let (directory, configuration) = try setUp(payload: data)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = option(data)
        let destination = directory.appendingPathComponent(model.fileName)
        try data.write(to: destination.appendingPathExtension("part"))

        try await withDeadline(30) {
            try await VoiceModelDownloader.download(model, to: destination, configuration: configuration) { _ in }
        }
        try expectEqual(try Data(contentsOf: destination), data)
        try expectEqual(StubModelProtocol.state.requests, 0, "A verified complete partial file must not be downloaded again")

        var corrupt = data
        corrupt[0] ^= 0xFF
        try corrupt.write(to: destination.appendingPathExtension("part"))
        try FileManager.default.removeItem(at: destination)
        try await withDeadline(30) {
            try await VoiceModelDownloader.download(model, to: destination, configuration: configuration) { _ in }
        }
        try expectEqual(try Data(contentsOf: destination), data)
        try expectEqual(StubModelProtocol.state.ranges, [nil], "A corrupt complete partial file must be downloaded from scratch")
    }

    private static func validatesResumedRanges() async throws {
        let data = payload(1 << 20)
        let (directory, configuration) = try setUp(payload: data)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = option(data)
        let destination = directory.appendingPathComponent(model.fileName)
        let partial = destination.appendingPathExtension("part")
        func download() async throws {
            try await withDeadline(30) {
                try await VoiceModelDownloader.download(model, to: destination, configuration: configuration) { _ in }
            }
        }

        for header in ["bytes 1000-5/\(data.count)", "bytes 1000-\(data.count - 1)/\(data.count + 1)",
                       "bytes 1000-garbage/\(data.count)", "bytes 1000--\(data.count - 1)//\(data.count)", "items 1000-\(data.count - 1)/\(data.count)"] {
            try data.prefix(1000).write(to: partial)
            StubModelProtocol.state.contentRange = header
            do {
                try await download()
                throw TestFailure(message: "Content-Range '\(header)' was accepted")
            } catch VoiceModelDownloadError.invalidRange {}
            try expect(!FileManager.default.fileExists(atPath: partial.path), "Invalid range '\(header)' must discard the prefix")
            try expect(!FileManager.default.fileExists(atPath: destination.path))
        }

        try data.prefix(1000).write(to: partial)
        StubModelProtocol.state.contentRange = "Bytes 1000-\(data.count - 1)/\(data.count)"
        try await download()
        try expectEqual(try Data(contentsOf: destination), data)

        try FileManager.default.removeItem(at: destination)
        try data.prefix(1000).write(to: partial)
        StubModelProtocol.state.contentRange = nil
        StubModelProtocol.state.ignoresRange = true
        try await download()
        try expectEqual(try Data(contentsOf: destination), data, "A 200 reply to a range request must restart from zero")

        try FileManager.default.removeItem(at: destination)
        try data.prefix(1000).write(to: partial)
        StubModelProtocol.state.ignoresRange = false
        StubModelProtocol.state.beforeResponse = {
            try? Data(data.prefix(500)).write(to: partial)
        }
        do {
            try await download()
            throw TestFailure(message: "A prefix that changed after hashing was resumed")
        } catch VoiceModelDownloadError.invalidRange {}
        try expect(!FileManager.default.fileExists(atPath: partial.path))
        try expect(!FileManager.default.fileExists(atPath: destination.path))

        var tampered = data.prefix(1000)
        tampered[tampered.startIndex] ^= 0xFF
        try data.prefix(1000).write(to: partial)
        StubModelProtocol.state.beforeResponse = { [tampered] in
            try? tampered.write(to: partial)
        }
        do {
            try await download()
            throw TestFailure(message: "A prefix rewritten after hashing was installed")
        } catch VoiceModelDownloadError.checksumMismatch {}
        try expect(!FileManager.default.fileExists(atPath: partial.path))
        try expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    private static func rejectsBadResponses() async throws {
        let data = payload(1 << 20)
        let (directory, configuration) = try setUp(payload: data)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("model.gguf")
        let partial = destination.appendingPathExtension("part")
        func download(_ model: LocalVoiceModelOption) async throws {
            try await withDeadline(30) {
                try await VoiceModelDownloader.download(model, to: destination, configuration: configuration) { _ in }
            }
        }

        do {
            try await download(option(data, sha256: String(repeating: "0", count: 64)))
            throw TestFailure(message: "A corrupt model was accepted")
        } catch VoiceModelDownloadError.checksumMismatch {}
        try expect(!FileManager.default.fileExists(atPath: destination.path))
        try expect(!FileManager.default.fileExists(atPath: partial.path))

        try data.prefix(1000).write(to: partial)
        StubModelProtocol.state.status = 503
        do {
            try await download(option(data))
            throw TestFailure(message: "An HTTP error was accepted")
        } catch VoiceModelDownloadError.httpStatus(let status) {
            try expectEqual(status, 503)
        }
        try expect(!FileManager.default.fileExists(atPath: destination.path))
        try expect(FileManager.default.fileExists(atPath: partial.path), "A transient HTTP error must keep the resumable prefix")

        StubModelProtocol.state.status = 416
        do {
            try await download(option(data))
            throw TestFailure(message: "An unsatisfiable range was accepted")
        } catch VoiceModelDownloadError.httpStatus(let status) {
            try expectEqual(status, 416)
        }
        try expect(!FileManager.default.fileExists(atPath: partial.path), "An unsatisfiable range must discard the prefix")

        StubModelProtocol.state.status = 200
        StubModelProtocol.state.rangeSkew = 10
        try data.prefix(1000).write(to: partial)
        do {
            try await download(option(data))
            throw TestFailure(message: "A mismatched Content-Range was appended")
        } catch VoiceModelDownloadError.invalidRange {}
        try expect(!FileManager.default.fileExists(atPath: partial.path), "A mismatched range must discard the prefix")
        try expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    private static func cancellationKeepsPartialFile() async throws {
        let data = payload(16 << 20)
        let (directory, configuration) = try setUp(payload: data, chunkDelay: 0.002)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = option(data)
        let destination = directory.appendingPathComponent(model.fileName)
        let started = ProgressLog()

        let task = Task {
            try await VoiceModelDownloader.download(model, to: destination, configuration: configuration) { started.record($0) }
        }
        let deadline = MonotonicTime.now() + 10
        while started.values.count < 3 && MonotonicTime.now() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        try expect(started.values.count >= 3, "Download did not start")
        task.cancel()
        do {
            _ = try await withDeadline(10) { try await task.value }
            throw TestFailure(message: "A cancelled download completed")
        } catch is CancellationError {}
        let partial = destination.appendingPathExtension("part")
        let kept = (try FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.intValue ?? 0
        try expect(kept > 0 && kept < data.count, "Cancelled download must keep its partial file")
        try expect(!FileManager.default.fileExists(atPath: destination.path))

        StubModelProtocol.state.chunkDelay = 0
        StubModelProtocol.state.ranges = []
        try await withDeadline(30) {
            try await VoiceModelDownloader.download(model, to: destination, configuration: configuration) { _ in }
        }
        try expectEqual(try Data(contentsOf: destination), data)
        try expectEqual(StubModelProtocol.state.ranges, ["bytes=\(kept)-"])
    }

    private static func cancelledBeforeStartFinishes() async throws {
        let data = payload(1 << 20)
        let (directory, configuration) = try setUp(payload: data)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = option(data)
        let destination = directory.appendingPathComponent(model.fileName)

        for _ in 0..<50 {
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await VoiceModelDownloader.download(model, to: destination, configuration: configuration) { _ in }
            }
            do {
                _ = try await withDeadline(5) { try await task.value }
                throw TestFailure(message: "A pre-cancelled download completed")
            } catch is CancellationError {}
        }
        try expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    private static func setUp(payload: Data, chunkDelay: TimeInterval = 0) throws -> (URL, URLSessionConfiguration) {
        StubModelProtocol.state.reset(payload: payload, chunkDelay: chunkDelay)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cloudglide-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubModelProtocol.self]
        return (directory, configuration)
    }

    private static func payload(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) })
    }

    private static func option(_ data: Data, sha256: String? = nil) -> LocalVoiceModelOption {
        LocalVoiceModelOption(
            id: "stub", displayName: "Stub", shortName: "Stub", badge: "", fileName: "stub.gguf",
            downloadURL: URL(string: "https://models.invalid/stub.gguf")!, expectedBytes: Int64(data.count), sizeLabel: "",
            expectedSHA256: sha256 ?? SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
            isDefault: false, supportedLanguages: ["en"])
    }

    /// Unlike a task group, this returns at the deadline even if the operation never finishes.
    @discardableResult
    private static func withDeadline<T: Sendable>(_ seconds: Double, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let work = Task { try await operation() }
        let outcome = OneShot<T>()
        return try await withCheckedThrowingContinuation { continuation in
            outcome.continuation = continuation
            Task {
                do { outcome.finish(.success(try await work.value)) } catch { outcome.finish(.failure(error)) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
                work.cancel()
                outcome.finish(.failure(TestFailure(message: "Download did not finish within \(seconds) s")))
            }
        }
    }
}

private final class OneShot<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<T, Error>?

    var continuation: CheckedContinuation<T, Error>? {
        get { lock.withLock { waiting } }
        set { lock.withLock { waiting = newValue } }
    }

    func finish(_ result: Result<T, Error>) {
        let resumed: CheckedContinuation<T, Error>? = lock.withLock {
            defer { waiting = nil }
            return waiting
        }
        resumed?.resume(with: result)
    }
}

private enum MonotonicTime {
    static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Double] = []
    private var mainThread = false

    func record(_ value: Double) {
        let onMain = Thread.isMainThread
        lock.withLock {
            recorded.append(value)
            mainThread = mainThread || onMain
        }
    }

    var values: [Double] { lock.withLock { recorded } }
    var sawMainThread: Bool { lock.withLock { mainThread } }
}

private final class StubServerState: @unchecked Sendable {
    private let lock = NSLock()
    private var _payload = Data()
    private var _chunkDelay: TimeInterval = 0
    private var _status = 200
    private var _rangeSkew = 0
    private var _contentRange: String?
    private var _ignoresRange = false
    private var _beforeResponse: (@Sendable () -> Void)?
    private var _ranges: [String?] = []
    private var _served = 0

    func reset(payload: Data, chunkDelay: TimeInterval) {
        lock.withLock {
            _payload = payload
            _chunkDelay = chunkDelay
            _status = 200
            _rangeSkew = 0
            _contentRange = nil
            _ignoresRange = false
            _beforeResponse = nil
            _ranges = []
            _served = 0
        }
    }

    var payload: Data { lock.withLock { _payload } }
    var chunkDelay: TimeInterval {
        get { lock.withLock { _chunkDelay } }
        set { lock.withLock { _chunkDelay = newValue } }
    }
    var status: Int {
        get { lock.withLock { _status } }
        set { lock.withLock { _status = newValue } }
    }
    var rangeSkew: Int {
        get { lock.withLock { _rangeSkew } }
        set { lock.withLock { _rangeSkew = newValue } }
    }
    var contentRange: String? {
        get { lock.withLock { _contentRange } }
        set { lock.withLock { _contentRange = newValue } }
    }
    var ignoresRange: Bool {
        get { lock.withLock { _ignoresRange } }
        set { lock.withLock { _ignoresRange = newValue } }
    }
    var beforeResponse: (@Sendable () -> Void)? {
        get { lock.withLock { _beforeResponse } }
        set { lock.withLock { _beforeResponse = newValue } }
    }
    var ranges: [String?] {
        get { lock.withLock { _ranges } }
        set { lock.withLock { _ranges = newValue } }
    }
    var requests: Int { ranges.count }
    var served: Int { lock.withLock { _served } }

    func record(range: String?) { lock.withLock { _ranges.append(range) } }
    func serve(_ count: Int) { lock.withLock { _served += count } }
}

private final class StubModelProtocol: URLProtocol, @unchecked Sendable {
    static let state = StubServerState()

    private let stopped = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let state = Self.state
        let range = request.value(forHTTPHeaderField: "Range")
        state.record(range: range)
        let payload = state.payload
        var start = 0
        if let range, range.hasPrefix("bytes="), let value = Int(range.dropFirst(6).dropLast()) { start = value }
        state.beforeResponse?()
        let status = state.status == 200 && start > 0 && !state.ignoresRange ? 206 : state.status
        let body = status == 206 ? payload.suffix(from: start + state.rangeSkew) : payload
        var headers = ["Content-Length": "\(body.count)"]
        if status == 206 {
            headers["Content-Range"] = state.contentRange
                ?? "bytes \(start + state.rangeSkew)-\(payload.count - 1)/\(payload.count)"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        let delay = state.chunkDelay
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            guard (200..<300).contains(status) else {
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            var index = body.startIndex
            while index < body.endIndex {
                if stopped.withLock({ isStopped }) { return }
                let end = min(index + 128 << 10, body.endIndex)
                state.serve(end - index)
                client?.urlProtocol(self, didLoad: body[index..<end])
                index = end
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            }
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        stopped.withLock { isStopped = true }
    }
}
