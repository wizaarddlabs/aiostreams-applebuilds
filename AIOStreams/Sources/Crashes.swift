import Foundation
import Renderer
import UIKit

/**
 * The last run's crash, which the page offers to send at its next start (`crash-report`), as upstream's Apple app
 * and the other apps keep one: the renderer's own report of a fatal signal or panic, an exception the app threw, or
 * the app ending while it was in front, as when the system ends it for its memory, which leaves no other trace.
 */
@MainActor
enum Crashes {
    private static let logLines = 80
    private static let frames = 8

    private static var kept: URL { AppLog.folder.appendingPathComponent("crash.json") }
    /// Present while the app is in front, so the next launch knows it ended there.
    private static var inUse: URL { AppLog.folder.appendingPathComponent("in-use") }

    /// At launch, before the page starts, which moves the renderer's log on to the next run.
    static func start() {
        // Moves the last run's app log aside first.
        AppLog.info("app", "looking for the last run's crash")
        NSSetUncaughtExceptionHandler { exception in
            let frames = exception.callStackSymbols.prefix(8).joined(separator: "\n")
            AppLog.warn("app", "crashed: \(exception.name.rawValue): \(exception.reason ?? "")\n\(frames)")
        }
        let renderer = RendererView.log(toFolder: AppLog.folder.path)
        let stopped = FileManager.default.fileExists(atPath: inUse.path)
        // When the app was last in front, before the marker goes.
        let lastInFront = modified(inUse)
        try? FileManager.default.removeItem(at: inUse)
        watchFront()
        guard renderer != nil || stopped else { return }
        let app = AppLog.tail("app.last.log", lines: logLines)
        let cause = thrown(in: app) ?? renderer?["cause"] as? String ?? "The app stopped while it was in use."
        let summary = "AIOStreams iOS \(AppInfo.version) on \(AppInfo.deviceModel), iOS \(UIDevice.current.systemVersion)\n\(cause)"
        let rendererLog = renderer?["log"] as? String ?? AppLog.tail("renderer.last.log", lines: logLines)
        let at = (renderer?["at"] as? NSNumber)?.doubleValue ?? lastInFront
        let report: [String: Any] = [
            "at": at,
            "summary": summary,
            "details": summary + "\n\nApp log:\n" + app + "\n\nRenderer log:\n" + rendererLog,
        ]
        if let json = JSON.encode(report) { try? json.write(to: kept, atomically: true, encoding: .utf8) }
        AppLog.warn("app", "the last run crashed: \(cause.split(separator: "\n").first ?? "")")
    }

    /// The page's question at its start: the report, or none.
    static func answer() -> [String: Any] {
        var answer = read() ?? [:]
        answer["type"] = "crash-report"
        return answer
    }

    /// The page showed it: it isn't offered again.
    static func seen(at: Double) {
        guard let report = read(), JSON.number(report["at"]) == at else { return }
        try? FileManager.default.removeItem(at: kept)
    }

    /// The renderer's log, for a problem report.
    static var rendererLog: String { AppLog.tail("renderer.log", lines: logLines) }

    private static func read() -> [String: Any]? {
        guard let data = try? Data(contentsOf: kept) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func watchFront() {
        let center = NotificationCenter.default
        let front = { FileManager.default.createFile(atPath: inUse.path, contents: nil) }
        let away = { try? FileManager.default.removeItem(at: inUse) }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in front() }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in away() }
        center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in away() }
    }

    /// An exception the last run logged as it ended, with the frames under it.
    private static func thrown(in log: String) -> String? {
        let lines = log.components(separatedBy: "\n")
        guard let at = lines.lastIndex(where: { $0.contains(" crashed: ") }),
              let start = lines[at].range(of: "crashed: ") else { return nil }
        let under = lines[(at + 1)...].prefix { $0.range(of: #"^\d{4}-\d\d-\d\d"#, options: .regularExpression) == nil }
        return ([String(lines[at][start.lowerBound...])] + under.prefix(frames)).joined(separator: "\n")
    }

    private static func modified(_ file: URL) -> Double {
        let date = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date ?? Date()
        return (date.timeIntervalSince1970 * 1000).rounded()
    }
}
