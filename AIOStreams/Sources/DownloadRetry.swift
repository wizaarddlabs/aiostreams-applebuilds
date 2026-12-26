import Foundation

/// When a failed download is tried again by itself, as upstream's Apple app does. Foundation only, so the
/// rules are tested without UIKit.
enum DownloadRetry {
    /// Seconds before each try, after which it shows as failed.
    static let waits: [TimeInterval] = [2, 5, 15, 30, 60]
    /// Before each more try at a subtitle or picture, which is left out after that.
    static let extraWaits: [TimeInterval] = [2, 5]

    static func wait(after tried: Int) -> TimeInterval? {
        waits.indices.contains(tried) ? waits[tried] : nil
    }

    /// Whether an answer may be another next time: the server's trouble, or too many requests. One going on
    /// from resume data asks where its address led before, which can have expired since: from the start, the
    /// address leads somewhere new.
    static func mayPass(status: Int, resumed: Bool) -> Bool {
        status >= 500 || status == 429 || status == 408 || (resumed && [401, 403, 404, 410].contains(status))
    }

    /// Whether a failure by `NSURLError` code may pass; 0 for one of another kind. One going on from resume data
    /// fails over a file where iOS has cleared away what it had fetched, and starts over without it.
    static func mayPass(code: Int?, resumed: Bool) -> Bool {
        guard let code else { return false }
        return !lasting.contains(code) && (resumed || !files.contains(code))
    }

    /// An address that can't be asked, or a certificate iOS refuses.
    private static let lasting: Set<Int> = [
        NSURLErrorBadURL, NSURLErrorUnsupportedURL, -1022, // App Transport Security
        NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
        NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
    ]

    /// A file it can't open or write, as on a full phone.
    private static let files: Set<Int> = [
        NSURLErrorCannotCreateFile, NSURLErrorCannotOpenFile, NSURLErrorCannotWriteToFile,
        NSURLErrorCannotRemoveFile, NSURLErrorCannotMoveFile,
    ]
}
