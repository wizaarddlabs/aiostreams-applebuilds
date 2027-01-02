#if canImport(AetherHost)
import AetherHost
#else
import AetherEngineFeatures
#endif
import AVFoundation
import CoreMedia
import Foundation

/**
 * Where the video is this moment, on the file's own time, as the player that shows it has it: AVPlayer, or the engine's
 * software one. The engine's clock is read every 0.1 s, 0.25 s on the software player, and comes a little late, by
 * another amount each time, so subtitles that ran on from it were late too until enough readings had told by how much.
 * Nothing is made up for here: each reading is right.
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
    /// Further from the engine's clock than it is ever late at 1x, the two aren't on the same time.
    private static let furthest = 0.5

    init(engine: AetherEngine) {
        self.engine = engine
    }

    /// nil where the player's time can't be told from the file's: the engine's clock does then. While it seeks, the
    /// player's time isn't the picture's.
    func now(playing: Bool) -> Reading? {
        guard let engine, playing || !engine.isSeeking else { return nil }
        // The software player's runs on the file's own time, its sound and its picture both on it.
        if let timebase = engine.softwarePresentationTimebase {
            return reading(CMTimebaseGetTime(timebase).seconds, timebase)
        }
        guard let item = engine.currentAVPlayerItem, let timebase = item.timebase else { return nil }
        // Empty but where the engine hands the file to AVPlayer: a playlist AVPlayer plays itself has a lead of its own.
        let axis = engine.presentationAxisMap
        guard !axis.isEmpty else { return nil }
        let at = item.currentTime().seconds
        // As the engine's own clock: what can only be read straight through is on AVPlayer's time.
        return reading(engine.isSequentialOrigin ? at : axis.sourceSeconds(forItemSeconds: at), timebase)
    }

    private func reading(_ seconds: Double?, _ timebase: CMTimebase) -> Reading? {
        follow(timebase)
        let effective = CMTimebaseGetEffectiveRate(timebase), rate = effective.isFinite ? max(0, effective) : 0
        guard let engine, let seconds, seconds.isFinite,
              abs(seconds - engine.clock.sourceTime) < Self.furthest * max(1, rate) else { return nil }
        return Reading(seconds: seconds, rate: rate)
    }

    /// The video is being closed: nothing of it is kept or listened to.
    func letGo() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        timebase = nil
    }

    private func follow(_ next: CMTimebase) {
        guard next !== timebase else { return }
        letGo()
        timebase = next
        observer = Self.listen(to: next) { [weak self] in
            MainActor.assumeIsolated { self?.changed() }
        }
    }

    /// Tells of a change of speed on the main thread. Handed on, not taken on the main queue: the player's own thread
    /// posts it and would wait for the main thread to have taken it, which waits for that thread as it closes the video.
    /// The app froze for good there. Outside the main actor, as it's called on the player's thread.
    private nonisolated static func listen(to timebase: CMTimebase, _ tell: @escaping @Sendable () -> Void) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(
            forName: Notification.Name(kCMTimebaseNotification_EffectiveRateChanged as String), object: timebase, queue: nil
        ) { _ in
            DispatchQueue.main.async { tell() }
        }
    }
}
