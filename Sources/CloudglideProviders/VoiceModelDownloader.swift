import CryptoKit
import Foundation

public enum VoiceModelDownloadError: Error, LocalizedError, Equatable {
    case httpStatus(Int)
    case invalidRange
    case checksumMismatch

    public var errorDescription: String? {
        switch self {
        case .httpStatus, .invalidRange: "Download failed. Try again."
        case .checksumMismatch: "Model checksum mismatch. Please retry."
        }
    }
}

/// Streams a voice model to disk from URLSession's delegate queue, so the network, file writes and
/// hashing never run on the caller's actor. An interrupted download keeps its `.part` file and
/// resumes with an HTTP range request; a prefix that cannot be resumed is discarded.
public enum VoiceModelDownloader {
    #if compiler(>=6.2)
    @concurrent
    #endif
    @discardableResult
    public static func download(
        _ model: LocalVoiceModelOption,
        to destination: URL? = nil,
        configuration: URLSessionConfiguration = .default,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let destination = destination ?? model.localURL()
        let partial = destination.appendingPathExtension("part")
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

        var hasher = SHA256()
        var offset: Int64 = 0
        let partialSize = (try? fileManager.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.int64Value ?? 0
        if partialSize > 0 && partialSize <= model.expectedBytes {
            offset = try hashContents(of: partial, into: &hasher)
            if offset == model.expectedBytes {
                if hexDigest(hasher) == model.expectedSHA256 {
                    return try promote(partial, to: destination)
                }
                try? fileManager.removeItem(at: partial)
                offset = 0
                hasher = SHA256()
            }
        } else {
            try? fileManager.removeItem(at: partial)
        }

        var request = URLRequest(url: model.downloadURL)
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let transfer = Transfer(file: partial, offset: offset, hasher: hasher,
                                expectedBytes: model.expectedBytes, progress: progress)
        let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: transfer.queue)
        defer { session.invalidateAndCancel() }

        var digest = try await transfer.run(session.dataTask(with: request))
        if offset > 0 && digest == model.expectedSHA256 {
            var whole = SHA256()
            _ = try hashContents(of: partial, into: &whole)
            digest = hexDigest(whole)
        }
        guard digest == model.expectedSHA256 else {
            try? fileManager.removeItem(at: partial)
            throw VoiceModelDownloadError.checksumMismatch
        }
        return try promote(partial, to: destination)
    }

    private static func promote(_ partial: URL, to destination: URL) throws -> URL {
        try Task.checkCancellation()
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.moveItem(at: partial, to: destination)
        return destination
    }

    fileprivate static func hexDigest(_ hasher: SHA256) -> String {
        hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func hashContents(of file: URL, into hasher: inout SHA256) throws -> Int64 {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var total: Int64 = 0
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: chunk)
            total += Int64(chunk.count)
        }
        return total
    }

    private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let queue: OperationQueue
        private let file: URL
        private let expectedBytes: Int64
        private let progress: @Sendable (Double) -> Void
        private var offset: Int64
        private var hasher: SHA256
        private var total: Int64 = 0
        private var lastPercent = -1
        private var handle: FileHandle?
        private var failure: Error?
        private let completion = NSLock()
        private var continuation: CheckedContinuation<String, Error>?
        private var result: Result<String, Error>?

        init(file: URL, offset: Int64, hasher: SHA256, expectedBytes: Int64, progress: @escaping @Sendable (Double) -> Void) {
            self.file = file
            self.offset = offset
            self.hasher = hasher
            self.expectedBytes = expectedBytes
            self.progress = progress
            queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            queue.qualityOfService = .utility
            queue.name = "Cloudglide voice model download"
        }

        /// The terminal result may arrive before the continuation is registered (a task cancelled
        /// before it starts still reports completion), so whichever side comes second resumes it.
        func run(_ task: URLSessionDataTask) async throws -> String {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let finished: Result<String, Error>? = completion.withLock {
                        if let result { return result }
                        self.continuation = continuation
                        return nil
                    }
                    if let finished {
                        continuation.resume(with: finished)
                    } else {
                        task.resume()
                    }
                }
            } onCancel: {
                task.cancel()
            }
        }

        private func finish(_ outcome: Result<String, Error>) {
            let waiting: CheckedContinuation<String, Error>? = completion.withLock {
                guard result == nil else { return nil }
                result = outcome
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(with: outcome)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            do {
                guard (200..<300).contains(status) else {
                    if status == 416 { try? FileManager.default.removeItem(at: file) }
                    throw VoiceModelDownloadError.httpStatus(status)
                }
                let handle: FileHandle
                if status == 206 {
                    let contentRange = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range")
                    guard offset > 0, let range = Self.parseContentRange(contentRange),
                          range == (offset, expectedBytes - 1, expectedBytes),
                          response.expectedContentLength < 0 || response.expectedContentLength == expectedBytes - offset,
                          let existing = try? FileHandle(forWritingTo: file) else {
                        try? FileManager.default.removeItem(at: file)
                        throw VoiceModelDownloadError.invalidRange
                    }
                    guard (try? existing.seekToEnd()) == UInt64(offset) else {
                        try? existing.close()
                        try? FileManager.default.removeItem(at: file)
                        throw VoiceModelDownloadError.invalidRange
                    }
                    handle = existing
                } else {
                    offset = 0
                    hasher = SHA256()
                    FileManager.default.createFile(atPath: file.path, contents: nil)
                    handle = try FileHandle(forWritingTo: file)
                }
                self.handle = handle
                total = expectedBytes
                report()
                completionHandler(.allow)
            } catch {
                failure = error
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard let handle, failure == nil else { return }
            do {
                try handle.write(contentsOf: data)
                hasher.update(data: data)
                offset += Int64(data.count)
                report()
            } catch {
                failure = error
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let handle {
                do {
                    try handle.synchronize()
                } catch {
                    failure = failure ?? error
                }
                do {
                    try handle.close()
                } catch {
                    failure = failure ?? error
                }
            }
            handle = nil
            if let failure {
                finish(.failure(failure))
            } else if let error {
                finish(.failure((error as? URLError)?.code == .cancelled ? CancellationError() : error))
            } else {
                finish(.success(VoiceModelDownloader.hexDigest(hasher)))
            }
        }

        /// Parses a single-range `Content-Range: bytes <first>-<last>/<length>` header.
        static func parseContentRange(_ header: String?) -> (Int64, Int64, Int64)? {
            guard let header else { return nil }
            let parts = header.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1)
            guard parts.count == 2, parts[0].lowercased() == "bytes" else { return nil }
            let rangeAndLength = parts[1].split(separator: "/", omittingEmptySubsequences: false)
            guard rangeAndLength.count == 2 else { return nil }
            let bounds = rangeAndLength[0].split(separator: "-", omittingEmptySubsequences: false)
            let fields = bounds + [rangeAndLength[1]]
            guard bounds.count == 2, fields.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
                  let first = Int64(bounds[0]), let last = Int64(bounds[1]), let length = Int64(rangeAndLength[1]),
                  first <= last, last < length else { return nil }
            return (first, last, length)
        }

        private func report() {
            let fraction = min(0.99, Double(offset) / Double(max(1, total)))
            let percent = Int(fraction * 100)
            guard percent > lastPercent else { return }
            lastPercent = percent
            progress(fraction)
        }
    }
}
