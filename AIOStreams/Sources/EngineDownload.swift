import Foundation

/**
 * A torrent's or usenet release's file, fetched through the stream engine inside the app (`EngineHost`),
 * which a background session can't read. So it moves only while the app runs: with the app on screen, or
 * with iOS's progress card up (iOS 26). What it has is kept in `part`, and it goes on from there.
 *
 * As upstream's Apple app fetches them (its `EngineTransfers` and `PartialFetch`).
 */
@MainActor
final class EngineDownload {
    private var task: Task<Void, Never>?
    // Not the download's ID, which a stopped fetch can still be letting go of.
    private let key = UUID().uuidString

    /// `ended` gets nil once `part` is the whole file, or what went wrong; not called after `stop`.
    init(_ release: String, to part: URL, after wait: TimeInterval,
         progress: @escaping (_ bytes: Int64, _ total: Int64?) -> Void, ended: @escaping (String?) -> Void) {
        task = Task { [key] in
            var failure: String?
            do {
                if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                try Task.checkCancellation()
                let url = try await EngineHost.shared.hold(key, release)
                try Task.checkCancellation()
                for try await (bytes, total) in try PartialFetch.start(url, to: part) {
                    guard !Task.isCancelled else { break }
                    progress(bytes, total)
                }
            } catch {
                failure = error.localizedDescription
            }
            // Again after a stop, whose own can come before the engine has opened it.
            EngineHost.shared.release(key)
            // Stopped: the stream ends then as if the file were whole.
            guard !Task.isCancelled else { return }
            ended(failure)
        }
    }

    func stop() {
        guard let task, !task.isCancelled else { return }
        task.cancel()
        EngineHost.shared.release(key)
    }
}

/// Fetches an address into a file, going on from the bytes the file has.
final class PartialFetch: NSObject, @unchecked Sendable {
    typealias Progress = (bytes: Int64, total: Int64?)

    private static let reportEvery: Int64 = 1 << 20

    private let part: FileHandle
    private let progress: AsyncThrowingStream<Progress, Error>.Continuation
    private var have: Int64
    private var total: Int64?
    private var reported: Int64 = 0
    private var failure: Error?
    private var isWhole = false

    static func start(_ url: URL, to part: URL) throws -> AsyncThrowingStream<Progress, Error> {
        let (told, progress) = AsyncThrowingStream.makeStream(of: Progress.self, bufferingPolicy: .bufferingNewest(1))
        let fetch = try PartialFetch(part, progress)
        var request = URLRequest(url: url)
        // A torrent can go a while without a peer that has the next piece.
        request.timeoutInterval = 300
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if fetch.have > 0 { request.setValue("bytes=\(fetch.have)-", forHTTPHeaderField: "Range") }
        let session = URLSession(configuration: .ephemeral, delegate: fetch, delegateQueue: nil)
        let task = session.dataTask(with: request)
        progress.onTermination = { _ in task.cancel() }
        task.resume()
        // It lets go of `fetch` once the task has ended.
        session.finishTasksAndInvalidate()
        return told
    }

    private init(_ part: URL, _ progress: AsyncThrowingStream<Progress, Error>.Continuation) throws {
        if !FileManager.default.fileExists(atPath: part.path) {
            FileManager.default.createFile(atPath: part.path, contents: nil)
        }
        self.progress = progress
        self.part = try FileHandle(forWritingTo: part)
        have = Int64(try self.part.seekToEnd())
    }
}

extension PartialFetch: URLSessionDataDelegate {
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler answer: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        do {
            switch http?.statusCode ?? 0 {
            case 416:
                // Nothing past what it has: whole, or not this file's bytes at all.
                let length = http?.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int64($0) }
                isWhole = have > 0 && (length == nil || length == have)
                if !isWhole {
                    try part.truncate(atOffset: 0)
                    throw DownloadPlaces.Refused(message: "What was kept of the file isn't right")
                }
                return answer(.cancel)
            case 200:
                try part.truncate(atOffset: 0)
                have = 0
            case 206: break
            case let status: throw DownloadPlaces.Refused(message: "The engine answered \(status)")
            }
            if response.expectedContentLength > 0 { total = have + response.expectedContentLength }
            reported = have
            progress.yield((have, total))
            answer(.allow)
        } catch {
            failure = error
            answer(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try part.write(contentsOf: data)
        } catch {
            failure = error
            return dataTask.cancel()
        }
        have += Int64(data.count)
        if have - reported >= Self.reportEvery {
            reported = have
            progress.yield((have, total))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        do {
            try part.close()
            if !isWhole {
                if let failure = failure ?? error { throw failure }
                if let total, have < total { throw DownloadPlaces.Refused(message: "The engine stopped before the end") }
            }
            progress.yield((have, total ?? have))
            progress.finish()
        } catch {
            progress.finish(throwing: error)
        }
    }
}
