import AetherEngineFeatures
import Foundation

/**
 * Picks of the file's own subtitles, as they're made in the player. Ported from the Apple TV app
 * (`AetherPlayer.pickSubtitleSettled`, `checkPickedSubtitle`).
 *
 * Picks close together settle into one, the last: each sends the engine's subtitle reader back to the playhead,
 * and a source that meters its requests refuses them after many in a row, which the engine then waits out for up
 * to a minute with nothing on screen.
 *
 * A pick sometimes showed nothing until the track was switched away and back. With the file's index the app knows
 * when the track's lines are, and watches the pick until one of them is on screen; where one is due and the engine
 * has none there, its reader is started again at the playhead, once. Without an index, only a pick that has decoded
 * no line at all after `wait` is read again.
 */
@MainActor
final class SubtitlePicker {
    typealias Line = (start: Double, end: Double)

    private let engine: AetherEngine
    /// The track's lines from the file's index, in milliseconds; nil without one.
    private let lines: (Int) async -> [Line]?
    /// Whether a pick may be checked: not live, nor a catch-up, whose panel may allow no second connection.
    private let checks: () -> Bool
    /// The reader is being started again, so the clear in between isn't the page's to hear of.
    private(set) var reselecting = false

    private var pending: Task<Void, Never>?
    private var check: Task<Void, Never>?
    private var lastPick: TimeInterval = -.infinity

    init(engine: AetherEngine, lines: @escaping (Int) async -> [Line]?, checks: @escaping () -> Bool) {
        self.engine = engine
        self.lines = lines
        self.checks = checks
    }

    /// Drops a pick still settling and a check under way, as the video they were for goes, or for none picked.
    func cancel() {
        pending?.cancel()
        pending = nil
        check?.cancel()
        check = nil
    }

    func pick(_ index: Int) {
        cancel()
        let now = ProcessInfo.processInfo.systemUptime
        let quiet = now - lastPick >= Self.settle
        lastPick = now
        guard !quiet else {
            engine.selectSubtitleTrack(index: index)
            return watch(index)
        }
        pending = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.settle * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.pending = nil
            self.lastPick = ProcessInfo.processInfo.systemUptime
            if self.engine.activeSubtitleTrackIndex != index { self.engine.selectSubtitleTrack(index: index) }
            self.watch(index)
        }
    }

    /// The pick starts over: cleared first, which lets go of the reader the engine had for it.
    private func startAgain(_ index: Int) {
        guard engine.activeSubtitleTrackIndex != nil else { return engine.selectSubtitleTrack(index: index) }
        reselecting = true
        engine.clearSubtitle()
        engine.selectSubtitleTrack(index: index)
        reselecting = false
    }

    private func watch(_ index: Int) {
        guard index < AetherEngine.externalSubtitleTrackIDBase, checks(), engine.hasFirstFrameReadyForDisplay,
              engine.videoRoute != .remoteBypass,
              let track = engine.subtitleTracks.first(where: { $0.id == index }) else { return }
        let name = "track \(index) (\(track.codec), \(track.language ?? "no language"))"
        check = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.look * 1_000_000_000))
            guard let self, self.stillPicked(index) else { return }
            // Read once per file, a second or so the first time; the page's sync may have read it already.
            let indexed = await self.lines(index)
            guard self.stillPicked(index) else { return }
            if let indexed { return await self.follow(index, name: name, lines: indexed) }
            guard !self.engine.isSeeking else { return }
            try? await Task.sleep(nanoseconds: UInt64((Self.wait - Self.look) * 1_000_000_000))
            guard self.stillPicked(index), !self.engine.isSeeking, self.engine.subtitleCues.isEmpty else { return }
            AppLog.info("subtitles", "\(name) picked: no line decoded and no index; starting its reader again")
            self.startAgain(index)
        }
    }

    /// Looks at the pick as it plays until one of its lines is on screen, or `longest` has passed.
    private func follow(_ index: Int, name: String, lines: [Line]) async {
        let began = ProcessInfo.processInfo.systemUptime
        var missed = 0, restarted = false
        while stillPicked(index), ProcessInfo.processInfo.systemUptime - began < Self.longest {
            if !engine.isSeeking, engine.state == .playing {
                let now = engine.sourceTime
                // One under way long enough for its decode to have landed, and not about to end.
                if let due = lines.first(where: { $0.start / 1000 <= now - Self.due && $0.end / 1000 > now + 0.2 }) {
                    if engine.subtitleCues.contains(where: { $0.startTime <= now && $0.endTime > now }) {
                        if restarted { AppLog.info("subtitles", "\(name) on screen after its reader started again") }
                        return
                    }
                    missed += 1
                    // The plain pick gets its own time first: starting again can open a connection.
                    if missed >= 2, ProcessInfo.processInfo.systemUptime - began >= Self.restartAfter {
                        guard !restarted else {
                            return AppLog.warn("subtitles", "\(name) still not on screen after its reader started again")
                        }
                        restarted = true
                        missed = 0
                        AppLog.info("subtitles", "\(name): the file's line at \(Int(due.start / 1000))s isn't decoded; starting its reader again")
                        startAgain(index)
                        try? await Task.sleep(nanoseconds: UInt64(Self.restartWait * 1_000_000_000))
                        continue
                    }
                } else {
                    missed = 0
                }
            }
            try? await Task.sleep(nanoseconds: UInt64(Self.step * 1_000_000_000))
        }
    }

    private func stillPicked(_ index: Int) -> Bool {
        !Task.isCancelled && engine.activeSubtitleTrackIndex == index
    }

    /// Picks closer together than this are one run, of which only the last is made.
    private static let settle: TimeInterval = 0.8
    /// How long after a pick its lines are first looked for.
    private static let look: TimeInterval = 0.75
    /// How far into a line it counts as due.
    private static let due: TimeInterval = 0.75
    /// Without an index, how long a pick has to decode any line.
    private static let wait: TimeInterval = 2
    private static let step: TimeInterval = 0.5
    private static let longest: TimeInterval = 120
    private static let restartAfter: TimeInterval = 6
    /// How long a reader started again gets to open the file, find the playhead and read.
    private static let restartWait: TimeInterval = 8
}
