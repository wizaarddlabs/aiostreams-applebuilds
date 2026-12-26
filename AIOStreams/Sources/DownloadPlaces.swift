import Foundation

/// Where a download's files may go, as the Android and desktop apps allow: a known media,
/// subtitle, image or details file at a relative path inside the downloads folder. Foundation
/// only, so the rules are tested without UIKit. Ported from the 9pbpsvr6f9-alt/aiostreams-ios fork.
enum DownloadPlaces {
    static let extensions: Set<String> = [
        "mkv", "mp4", "m4v", "avi", "mov", "webm", "ts", "m2ts", "wmv", "flv", "mpg", "mpeg", "ogv",
        "3gp", "srt", "vtt", "ass", "ssa", "sub", "sup", "idx", "ttml", "jpg", "jpeg", "png", "webp",
        "avif", "json",
    ]

    /// Names Windows refuses, for files copied off the device.
    private static let reserved: Set<String> = [
        "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8",
        "COM9", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
    ]

    struct Refused: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The file for `relative` inside `folder`, or an error naming what is wrong with it.
    static func place(_ folder: URL, _ relative: String) throws -> URL {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty else { throw Refused(message: "no file name") }
        for part in parts {
            let stem = part.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
                .first.map { String($0).uppercased() } ?? ""
            let bad = part.isEmpty || part == "." || part == ".." || part.count > 200
                || part.hasSuffix(".") || part.hasSuffix(" ")
                || part.unicodeScalars.contains { $0.properties.generalCategory == .control || "<>:\"\\|?*".unicodeScalars.contains($0) }
                || reserved.contains(stem)
            if bad { throw Refused(message: "\(part) is not a usable name") }
        }
        let ext = (relative as NSString).pathExtension.lowercased()
        guard extensions.contains(ext) else { throw Refused(message: "\(relative) is not a media file") }
        let file = parts.reduce(folder) { $0.appendingPathComponent($1) }
        guard isInside(folder, file.path) else { throw Refused(message: "\(relative) leaves the downloads folder") }
        return file
    }

    /// The partial file a download writes before it is complete.
    static func part(of file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent(file.lastPathComponent + ".part")
    }

    /// Makes the folder `file` goes in. The one at the top is kept out of backups, as episodes can be many
    /// gigabytes; on the downloads folder itself, which is the app's Documents, that wouldn't hold.
    static func makeFolder(for file: URL, in folder: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        keepOutOfBackups(file, in: folder)
    }

    static func keepOutOfBackups(_ file: URL, in folder: URL) {
        let root = folder.standardizedFileURL.pathComponents, parts = file.standardizedFileURL.pathComponents
        guard parts.count > root.count + 1 else { return }
        var top = folder.appendingPathComponent(parts[root.count], isDirectory: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? top.setResourceValues(values)
    }

    /**
     * Moves everything in `old` to the same place in `folder`, a file at a time, and says how many moved and
     * how many are left. Both are on one volume, so a file moves whole and at once: one stopped halfway leaves
     * each file in one folder or the other, and the next launch goes on. A file already at the new place is
     * never written over; the old one goes only if they're the same size.
     */
    static func move(from old: URL, to folder: URL) -> (moved: Int, left: Int) {
        let files = FileManager.default
        guard let paths = try? files.subpathsOfDirectory(atPath: old.path) else { return (0, 0) }
        var moved = 0, left = 0, folders: [URL] = []
        for path in paths {
            let from = old.appendingPathComponent(path), to = folder.appendingPathComponent(path)
            var isFolder: ObjCBool = false
            guard files.fileExists(atPath: from.path, isDirectory: &isFolder) else { continue }
            if isFolder.boolValue {
                folders.append(from)
                continue
            }
            do {
                if files.fileExists(atPath: to.path) {
                    guard let bytes = size(of: from), bytes == size(of: to) else { left += 1; continue }
                    try files.removeItem(at: from)
                } else {
                    try makeFolder(for: to, in: folder)
                    try files.moveItem(at: from, to: to)
                }
                moved += 1
            } catch {
                left += 1
            }
        }
        // The deepest first; one that still holds something stays.
        for url in folders.sorted(by: { $0.path.count > $1.path.count }) + [old]
        where (try? files.contentsOfDirectory(atPath: url.path).isEmpty) == true {
            try? files.removeItem(at: url)
        }
        return (moved, left)
    }

    static func size(of file: URL) -> Int? {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.intValue
    }

    /// Whether `path` (a plain path or a file URL) names a file inside `folder`.
    static func isInside(_ folder: URL, _ path: String) -> Bool {
        let plain = path.hasPrefix("file://") ? (URL(string: path)?.path ?? "") : path
        guard plain.hasPrefix("/") else { return false }
        let root = folder.standardizedFileURL.path
        let candidate = URL(fileURLWithPath: plain).standardizedFileURL.path
        return candidate.hasPrefix(root + "/")
    }
}
