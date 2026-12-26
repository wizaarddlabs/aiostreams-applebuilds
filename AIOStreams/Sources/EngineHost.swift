import UIKit
#if canImport(AIOStreamsEngine)
import AIOStreamsEngine
#endif

/// AIOStreams' torrent and usenet engine (native/engine), run inside the app as upstream's
/// Android and desktop apps run it: stream messages go to it as JSON (the page's on iPhone, the
/// app's own on Apple TV), and it answers with loopback addresses for the player, which plays
/// them like any other stream.
///
/// iOS takes a suspended app's sockets away, the engine's loopback listener among them, which then fails
/// for good. So it stops a while after the app leaves the screen with nothing playing on, and once the app
/// is back it starts again and opens the page's streams again. They come back at other addresses, which
/// only the player is told of (`moved`): the page keeps the ones it was given, and `current` says where
/// they are now. As upstream's Apple app has it (its `EngineChannel`).
@MainActor
final class EngineHost {
    static let shared = EngineHost()

    /// Whether this build has the engine, which the page is told as `torrents` and `usenet`.
    nonisolated static var available: Bool {
        #if canImport(AIOStreamsEngine)
        true
        #else
        false
        #endif
    }

    /// The page messages the engine answers (the engine repo's README, "Inside the AIOStreams apps").
    nonisolated static func handles(_ type: String) -> Bool {
        type.hasPrefix("stream-") || type.hasPrefix("engine-") || type.hasPrefix("torrent-")
    }

    /// Where its answers go, as JSON text: the page through the bridge, or the Apple TV's streams.
    var send: (String) -> Void = { _ in }

    /// Hears the page's address of a stream that was opened again, or couldn't be.
    var moved: (_ address: String) -> Void = { _ in }
    /// Whether something plays on with the app off the screen, asked as the engine is about to stop.
    var playsAway: () -> Bool = { false }
    /// Whether a download through it goes on with the app off the screen, under iOS's progress card.
    var downloadsAway: () -> Bool = { false }
    /// Hears that downloads may go through it (`mayHold`), or at false that those that do must let go.
    var holding: (Bool) -> Void = { _ in }

    /// A stream the page has open.
    private struct Stream {
        /// The page's messages for it, as JSON, sent again to the next host.
        let request: String
        var choice: String?
        var stats: String?
        /// What the page knows it by.
        var address: String?
        /// Where it is now; nil while it's opened again.
        var current: String?
        /// It couldn't be opened again.
        var isGone = false
    }

    private var streams: [String: Stream] = [:]
    private var settings: String?
    private var running = false
    /// It runs with settings from before the page's last.
    private var outdated = false
    /// Counts the hosts, so nothing one said before it stopped is taken for the next one's.
    private var run = 0
    private var needed = true
    private var ending: (timer: Timer, task: UIBackgroundTaskIdentifier)?
    /// Kept through a short look at another app.
    private static let grace: TimeInterval = 15
    /// Calls to the engine in order, off the main thread, as one can wait seconds on a host that's stopping.
    private let queue = DispatchQueue(label: "io.github.aiostreams.engine", qos: .userInitiated)

    nonisolated static var version: String? {
        #if canImport(AIOStreamsEngine)
        guard let text = aio_engine_version() else { return nil }
        defer { aio_engine_free(text) }
        return String(cString: text)
        #else
        return nil
        #endif
    }

    /// A page message for it, as JSON and as read.
    func receive(_ json: String, _ message: [String: Any]) {
        let type = message["type"] as? String ?? "", id = message["id"] as? String
        // Kept for every host: one that isn't running gets them as it starts.
        var kept = true
        switch type {
        case "engine-settings":
            // It takes no other settings, a VPN's among them, while it has a file open: downloads let go of
            // theirs, and with a stream of the page's open it starts again once that has closed.
            let changes = settings != json
            if changes, settings != nil {
                outdated = running && !streams.isEmpty
                holding(false)
            }
            settings = json
            if changes { holdAgain() }
        case "stream-open": if let id { streams[id] = Stream(request: json) }
        case "stream-choose": if let id { streams[id]?.choice = json }
        case "stream-stats": if let id { streams[id]?.stats = json }
        case "stream-close": if let id { streams[id] = nil } else { streams = [:] }
        default: kept = false
        }
        if outdated, streams.isEmpty { return restart() }
        if running { return push(json) }
        // Nothing to start one for, or it would only end with the app's suspension.
        guard needed, !kept || type == "stream-open", start() else { return }
        if !kept { push(json) }
    }

    /// Where the stream the page knows by `address` is now; any other address as it is.
    func current(_ address: String) -> String {
        streams.values.first { $0.address == address }?.current ?? address
    }

    /// Whether `address`, the page's for a stream or where it is now, is one the engine serves.
    func serves(_ address: String) -> Bool {
        streams.values.contains { $0.address == address || $0.current == address }
    }

    /// Whether the stream the page knows by `address` has stopped and isn't open again yet.
    func isMoving(_ address: String) -> Bool {
        streams.values.contains { $0.address == address && $0.current == nil && !$0.isGone }
    }

    /// Whether the app is in front, or plays on from behind.
    func setNeeded(_ next: Bool) {
        needed = next
        if next {
            stopEnding()
            if !running, !streams.isEmpty { _ = start() }
        } else if running, ending == nil {
            let task = UIApplication.shared.beginBackgroundTask(withName: "Keep the stream engine") { [weak self] in
                self?.end()
            }
            let timer = Timer.scheduledTimer(withTimeInterval: Self.grace, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Started playing meanwhile, as the Picture in Picture window can.
                    if self.playsAway() || self.downloadsAway() { return self.setNeeded(true) }
                    // One the page waits for, as the next episode's with the screen off: for as long as iOS lets it.
                    if self.streams.values.contains(where: { $0.address == nil }) { return }
                    self.end()
                }
            }
            ending = (timer, task)
        }
    }

    /// Off the screen, whether it's needed goes by what plays and downloads.
    func followAway() {
        guard UIApplication.shared.applicationState == .background else { return }
        setNeeded(playsAway() || downloadsAway())
    }

    /// Whether a download may go through it: not before the page has said how it's to connect, through a VPN
    /// for one, nor in an app iOS started in the background, which it would only suspend again.
    var mayHold: Bool {
        Self.available && needed && !outdated && settings != nil
            && (UIApplication.shared.applicationState != .background || playsAway() || downloadsAway())
    }

    /// Opens a release's file for a download, the page's `torrent` or `usenet` as JSON, and gives the address
    /// to read it at, once it can be. It stays open until `release`, or until the engine stops.
    func hold(_ key: String, _ release: String) async throws -> URL {
        #if canImport(AIOStreamsEngine)
        guard settings != nil, !outdated, running || (mayHold && start()) else { throw Failure(message: "The stream engine isn't running") }
        let answer: String? = await withCheckedContinuation { answered in
            // After the start and the settings, and then off that queue, as it waits for the file.
            queue.async {
                DispatchQueue.global(qos: .utility).async {
                    let text = aio_engine_hold(key, release, Self.holdMs)
                    defer { aio_engine_free(text) }
                    answered.resume(returning: text.map { String(cString: $0) })
                }
            }
        }
        let message = answer.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Any]
        guard let url = (message?["url"] as? String).flatMap(URL.init(string:)) else {
            throw Failure(message: message?["error"] as? String ?? "The stream engine failed")
        }
        return url
        #else
        throw Failure(message: "This build has no stream engine")
        #endif
    }

    func release(_ key: String) {
        #if canImport(AIOStreamsEngine)
        queue.async { aio_engine_release(key) }
        #endif
    }

    /// How long a torrent has to find its peers and first pieces, or a release to be read.
    private nonisolated static let holdMs: UInt64 = 120_000

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Stops it, for the next stream or download to start it with the settings it has now.
    private func restart() {
        AppLog.info("engine", "stopped for its new settings")
        holding(false)
        running = false
        outdated = false
        run += 1
        #if canImport(AIOStreamsEngine)
        queue.async { _ = aio_engine_stop() }
        #endif
        holdAgain()
    }

    /// The app is in front: only now does iOS say so, and grant a progress card.
    func inFront() { if mayHold { holding(true) } }

    /// Once what is being done to it is done.
    private func holdAgain() {
        DispatchQueue.main.async { MainActor.assumeIsolated { if self.mayHold { self.holding(true) } } }
    }

    private func stopEnding() {
        guard let ending else { return }
        self.ending = nil
        ending.timer.invalidate()
        UIApplication.shared.endBackgroundTask(ending.task)
    }

    private func end() {
        guard let ending else { return }
        self.ending = nil
        ending.timer.invalidate()
        holding(false)
        running = false
        outdated = false
        run += 1
        for id in streams.keys { streams[id]?.current = nil }
        AppLog.info("engine", "stopped with the app away, \(streams.count) streams open")
        queue.async {
            #if canImport(AIOStreamsEngine)
            _ = aio_engine_stop()
            #endif
            DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(ending.task) }
        }
    }

    private func push(_ json: String) {
        #if canImport(AIOStreamsEngine)
        let isSettings = json.contains("\"engine-settings\"")
        queue.async {
            let json = isSettings ? Self.withRoomFor(json) : json
            if !aio_engine_send(json) {
                AppLog.warn("engine", "a message it doesn't take: \(json.prefix(80))")
            }
        }
        #endif
    }

    private func heard(_ json: String, run: Int) {
        guard run == self.run else { return }
        guard let message = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let id = message["id"] as? String, let stream = streams[id] else { return send(json) }
        // Of one the page had already, news of its opening again is the app's alone.
        let again = stream.address != nil && stream.current == nil && !stream.isGone
        switch message["type"] as? String {
        case "stream-ready":
            guard let url = message["url"] as? String else { break }
            streams[id]?.current = url
            streams[id]?.isGone = false
            guard let address = stream.address else {
                streams[id]?.address = url
                break
            }
            AppLog.info("engine", "stream \(id) is open again")
            if let stats = stream.stats { push(stats) }
            return moved(address)
        case "stream-files":
            // The page's pick from the release, made the first time.
            if let choice = stream.choice { return push(choice) }
        case "stream-failed", "stream-problem":
            guard again, let address = stream.address else { break }
            AppLog.warn("engine", "stream \(id) couldn't be opened again: \(json.prefix(200))")
            streams[id]?.isGone = true
            return moved(address)
        default:
            break
        }
        send(json)
    }

    /**
     * The page's Keep on disk, capped at a quarter of what the device has free, what the cache already holds
     * counted as free, as the engine keeps to the size it's given whatever the space. As on the Apple TV
     * (its `EngineStreams`). Asked again each time the settings go to a host.
     */
    private nonisolated static func withRoomFor(_ json: String) -> String {
        guard var message = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              message["type"] as? String == "engine-settings",
              let asked = (message["cache"] as? NSNumber)?.int64Value, asked > 0,
              let free = (try? FileManager.default.attributesOfFileSystem(forPath: folder.path)[.systemFreeSize]
                  as? NSNumber)?.int64Value else { return json }
        // The engine's disk caches in its folder: torrents' pieces and usenet's articles.
        let held = ["cache", "usenet-cache"].reduce(Int64(0)) { $0 + bytes(in: folder.appendingPathComponent($1, isDirectory: true)) }
        let kept = min(asked, (free + held) / 4)
        guard kept != asked else { return json }
        AppLog.info("engine", "disk cache: \(asked >> 20) MiB asked, \(kept >> 20) MiB kept (\(held >> 20) MiB held, \(free >> 20) MiB free)")
        message["cache"] = kept
        guard let capped = try? JSONSerialization.data(withJSONObject: message) else { return json }
        return String(decoding: capped, as: UTF8.self)
    }

    private nonisolated static func bytes(in folder: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walk {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    /// Its state (what torrents it has seen, how they played) and its disk cache, which the
    /// system may clear when space runs low.
    private nonisolated static var folder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Engine", isDirectory: true)
    }

    /**
     * The engine's size for this device, by its memory. The phone profile's 48 MB of pieces let it fetch only
     * about 29 MB ahead of the player, 3 s of a remux, with 20 peers once steady, so a torrent fell behind its
     * bitrate and buffered (measured on the Apple TV, whose own profile is as small). With 4 GB or more, the
     * desktop app's: 128 MB, with 100 then 40 peers. Not the largest, the Apple TV's with that much: its 512 MB
     * of pieces is a lot for an iPhone to hold with the app away, in the Picture in Picture window. The disk
     * cache and upload are the page's settings with either.
     */
    private nonisolated static var profile: String {
        ProcessInfo.processInfo.physicalMemory >= 3_500 << 20 ? "desktop" : "phone"
    }

    /// The engine's own log lines, so a stream that fails leaves its reason in a report: its warnings in the app's
    /// log, and the last of them all apart (`recentLog`), as they'd push out the rest.
    private nonisolated static let logs: Bool = {
        #if canImport(AIOStreamsEngine)
        return aio_engine_set_logger { line in
            guard let line else { return }
            let text = String(cString: line)
            logLock.lock()
            logLines.append(text)
            if logLines.count > 80 { logLines.removeFirst(logLines.count - 80) }
            logLock.unlock()
            if !text.hasPrefix("INFO") { AppLog.warn("engine", text) }
        }
        #else
        return false
        #endif
    }()
    private nonisolated static let logLock = NSLock()
    private nonisolated(unsafe) static var logLines: [String] = []

    /// The engine's last log lines, newest last.
    nonisolated static var recentLog: [String] {
        logLock.lock()
        defer { logLock.unlock() }
        return logLines
    }

    /// Starts it with the page's settings and the streams it has open; its engines start with their first
    /// stream. On the first message that needs it.
    private func start() -> Bool {
        #if canImport(AIOStreamsEngine)
        let dir = Self.folder
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        running = true
        run += 1
        let run = self.run
        queue.async {
            _ = Self.logs
            let started = aio_engine_start(dir.path, Self.profile, { context, json in
                guard let json else { return }
                let text = String(cString: json), run = Int(bitPattern: context)
                DispatchQueue.main.async { MainActor.assumeIsolated { EngineHost.shared.heard(text, run: run) } }
            }, UnsafeMutableRawPointer(bitPattern: run))
            if started {
                AppLog.info("engine", "started \(Self.version ?? "?") in \(dir.lastPathComponent), \(Self.profile) size")
            } else {
                AppLog.warn("engine", "couldn't start")
                DispatchQueue.main.async { MainActor.assumeIsolated { EngineHost.shared.couldntStart(run) } }
            }
        }
        if let settings { push(settings) }
        for id in streams.keys.sorted() { if let stream = streams[id] { push(stream.request) } }
        return true
        #else
        return false
        #endif
    }

    /// The next message tries again; a stream being opened again is given up on.
    private func couldntStart(_ run: Int) {
        guard run == self.run else { return }
        running = false
        self.run += 1
        for (id, stream) in streams where stream.current == nil {
            guard let address = stream.address else { continue }
            streams[id]?.isGone = true
            moved(address)
        }
    }
}
