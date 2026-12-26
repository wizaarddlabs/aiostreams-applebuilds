import AetherEngineFeatures
import Combine
import Foundation

/**
 * The page's `player-subtitle-lines`: when the lines of one of the file's own subtitles show, for its automatic
 * sync, which lines an added subtitle up against them. All at once from the file's index where it has one; for a
 * text track, and for any without an index (a TS file, a source read straight through, an index that couldn't be
 * read), also as the engine decodes the track on its second subtitle channel, which leaves what's on screen alone.
 * Ported from the Apple TV app (`AetherPlayer.watchLines`).
 */
@MainActor
final class SubtitleLines {
    typealias Line = (start: Double, end: Double)

    private let engine: AetherEngine
    /// Every line of a track from the file's index, in milliseconds; nil without one.
    private let indexed: (Int) async -> [Line]?
    /// Where in the programme the engine's clock starts, for a catch-up's archive.
    private let offset: () -> Double
    /// The track being read, whose reach the engine is told of (`PlayerChannel.applySubtitleReach`).
    private(set) var track: Int? { didSet { if track != oldValue { changed() } } }
    private let changed: () -> Void

    private var send: (([[String: Double]]) -> Void)?
    private var indexSent = false
    private var sent = SentLines()
    private var reading: Task<Void, Never>?
    private var decoding: AnyCancellable?

    init(engine: AetherEngine, indexed: @escaping (Int) async -> [Line]?, offset: @escaping () -> Double,
         changed: @escaping () -> Void) {
        self.engine = engine
        self.indexed = indexed
        self.offset = offset
        self.changed = changed
    }

    /// - Parameter catchUp: a catch-up's archive, whose picture tracks go without: decoding one starts a second
    ///   read of the source, which a panel allowing one connection may refuse or use to break playback.
    func start(_ index: Int, catchUp: Bool, send: @escaping ([[String: Double]]) -> Void) {
        stop()
        guard let own = engine.subtitleTracks.first(where: { $0.id == index && !$0.isExternal }) else {
            return AppLog.info("subtitles", "sync: track \(index) isn't one of the file's own")
        }
        let pictures = PlayerChannel.isPictureCodec(own.codec)
        guard !(catchUp && pictures) else { return AppLog.info("subtitles", "sync: no second read of a catch-up's pictures") }
        self.send = send
        track = index
        read(pictures: pictures)
    }

    func stop() {
        pause()
        send = nil
        track = nil
        indexSent = false
        sent = SentLines()
    }

    /// The engine's second channel goes with a load, so a reopened one asks for it again (`resume`), keeping what
    /// was sent: only lines the page hasn't had go to it.
    func pause() {
        reading?.cancel()
        reading = nil
        guard decoding != nil else { return }
        decoding = nil
        engine.clearSecondarySubtitle()
    }

    func resume() {
        guard let track, let own = engine.subtitleTracks.first(where: { $0.id == track }) else { return }
        sent.load += 1
        read(pictures: PlayerChannel.isPictureCodec(own.codec))
    }

    private func read(pictures: Bool) {
        guard let index = track else { return }
        reading = Task { [weak self] in
            let lines = await self?.indexed(index)
            guard let self, !Task.isCancelled, self.track == index else { return }
            if let lines, !lines.isEmpty {
                if !self.indexSent {
                    self.indexSent = true
                    AppLog.info("subtitles", "sync: \(lines.count) lines of track \(index) from the file's index")
                    self.send?(lines.map { ["startMs": $0.start, "endMs": $0.end] })
                }
                // A picture's decoded end can still change after it shows, so its index is enough.
                if pictures { return }
            }
            AppLog.info("subtitles", "sync: reading track \(index)'s lines as it's decoded")
            self.decode(index, pictures: pictures)
        }
    }

    /// A picture's end isn't its own: the engine leaves it open and closes it from the next one, so a picture goes
    /// once the playhead has passed its end, one line for all of a display set. A text line's is its own at once.
    private func decode(_ index: Int, pictures: Bool) {
        engine.selectSecondarySubtitleTrack(index: index)
        let offset = offset()
        var last: Double?
        decoding = engine.$secondarySubtitleCues
            .combineLatest(engine.clock.$sourceTime)
            .sink { [weak self] cues, playhead in
                guard let self, self.track == index else { return }
                // Pictures behind a jump may be closed at the landing rather than at their own end: left out.
                let jumped = last.map { abs(playhead - $0) > Self.jump } ?? false
                last = playhead
                var lines: [Line] = []
                if pictures {
                    var ends: [Double: Double] = [:]
                    for cue in cues where cue.endTime > cue.startTime {
                        let end = cue.endTime - cue.startTime >= Self.openEnded ? Double.infinity : cue.endTime
                        ends[cue.startTime] = max(ends[cue.startTime] ?? 0, end)
                    }
                    for (start, end) in ends where start < playhead {
                        if jumped {
                            _ = self.sent.insert(start: start + offset, end: nil)
                        } else if end <= playhead, self.sent.insert(start: start + offset, end: nil) {
                            lines.append((start + offset, end + offset))
                        }
                    }
                } else {
                    for cue in cues where cue.endTime > cue.startTime && cue.endTime - cue.startTime < Self.openEnded {
                        let start = cue.startTime + offset, end = cue.endTime + offset
                        if self.sent.insert(start: start, end: end) { lines.append((start, end)) }
                    }
                }
                guard !lines.isEmpty else { return }
                self.send?(lines.sorted { $0.start < $1.start }.map { ["startMs": $0.start * 1000, "endMs": $0.end * 1000] })
            }
    }

    /// The engine's open end for a line whose end hasn't come, an hour being past any authored one.
    private static let openEnded: Double = 3600
    /// A playhead move between two of the clock's ticks that only a seek makes.
    private static let jump: Double = 3
}

/**
 * The lines sent to the page's sync, each with the load that decoded it. Within a load a line is the same line only
 * at the same times. Across a catch-up's reopened loads, whose clocks the minute offset only brings near, one starting
 * within `near` with a like length is taken for the same. A picture's line goes by its start alone.
 */
private struct SentLines {
    private var buckets: [Int: [(start: Double, end: Double?, load: Int)]] = [:]
    /// The load lines are being decoded on now, counted from the watch's first.
    var load = 0
    private static let near = 1.5, exact = 0.05, likeLength = 0.25

    /// Records the line; false when it was sent already.
    mutating func insert(start: Double, end: Double?) -> Bool {
        let key = Int(start.rounded(.down))
        for bucket in (key - 2)...(key + 2) {
            for line in buckets[bucket] ?? [] {
                let sameLoad = line.load == load
                guard abs(line.start - start) <= (sameLoad ? Self.exact : Self.near) else { continue }
                switch (end, line.end) {
                case (nil, nil):
                    return false
                case let (end?, had?):
                    if abs((had - line.start) - (end - start)) <= (sameLoad ? Self.exact : Self.likeLength) { return false }
                default:
                    continue
                }
            }
        }
        buckets[key, default: []].append((start, end, load))
        return true
    }
}
