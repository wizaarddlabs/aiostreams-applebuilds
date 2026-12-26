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

    /// Whether a failure by `NSURLError` code may pass; 0 for one of another kind.
    static func mayPass(code: Int?) -> Bool {
        guard let code else { return false }
        return !lasting.contains(code)
    }

    /// An address that can't be asked, a certificate iOS refuses, or a file it can't write, as on a full phone.
    private static let lasting: Set<Int> = [
        NSURLErrorBadURL, NSURLErrorUnsupportedURL, -1022, // App Transport Security
        NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
        NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
        NSURLErrorCannotCreateFile, NSURLErrorCannotOpenFile, NSURLErrorCannotWriteToFile,
        NSURLErrorCannotRemoveFile, NSURLErrorCannotMoveFile,
    ]
}
