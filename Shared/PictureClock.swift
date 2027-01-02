#if canImport(AetherHost)
import AetherHost
#else
import AetherEngineFeatures
#endif
import AVFoundation
import CoreMedia
import Foundation

/**
 * Where the video is this moment, on the file's own time, as AVPlayer has it. The engine's clock is read about every
 * 0.1 s and comes a little late, by another amount each time, so subtitles that ran on from it were late too until
 * enough readings had told by how much. Nothing is made up for here: each reading is right.
 */
@MainActor
final class PictureClock {
    struct Reading {
        let seconds: Double
        /// Seconds of the video a second, 0 while it stands: also as it's to play and hasn't begun.
        let rate: Double
    }

    /// The video began to move, stopped or changed speed.
    var changed: () -> Void = {}
    private weak var engine: AetherEngine?
    private var timebase: CMTimebase?
    private var observer: NSObjectProtocol?
    /// Further from the engine's clock than it is ever late, the two aren't on the same time.
    private static let furthest = 0.5

    init(engine: AetherEngine) {
        self.engine = engine
    }

    /// nil where AVPlayer doesn't play the video, or its time can't be told from the file's: the engine's clock does
    /// then. While it seeks, AVPlayer's time isn't the picture's.
    func now(playing: Bool) -> Reading? {
        guard let engine, playing || !engine.isSeeking, let item = engine.currentAVPlayerItem,
              let timebase = item.timebase else { return nil }
        // Empty but where the engine hands the file to AVPlayer: a playlist AVPlayer plays itself has a lead of its own.
        let axis = engine.presentationAxisMap
        guard !axis.isEmpty else { return nil }
        follow(timebase)
        let at = item.currentTime().seconds
        // As the engine's own clock: what can only be read straight through is on AVPlayer's time.
        let source = engine.isSequentialOrigin ? at : axis.sourceSeconds(forItemSeconds: at)
        guard let source, source.isFinite, abs(source - engine.clock.sourceTime) < Self.furthest else { return nil }
        let rate = CMTimebaseGetEffectiveRate(timebase)
        return Reading(seconds: source, rate: rate.isFinite ? max(0, rate) : 0)
    }

    private func follow(_ next: CMTimebase) {
        guard next !== timebase else { return }
        timebase = next
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = NotificationCenter.default.addObserver(
            forName: Notification.Name(kCMTimebaseNotification_EffectiveRateChanged as String), object: next, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.changed() }
        }
    }
}
