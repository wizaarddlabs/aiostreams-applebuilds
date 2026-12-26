import AetherEngineFeatures
import MediaPlayer
import UIKit

/// The lock screen's and Control Center's view of what plays, whose buttons go to the page as `media-key`.
@MainActor
final class NowPlaying {
    var onKey: ([String: Any]) -> Void = { _ in }

    /// Where the video is, as the page has it.
    struct Reading {
        var seconds: Double = 0
        var duration: Double?
        var isLive = false
        var speed: Double = 1
    }
    var reading: () -> Reading = { .init() }

    private let engine: AetherEngine
    private var info: [String: Any] = [:]
    private var artworkURL: String?
    private var registered = false

    init(engine: AetherEngine) {
        self.engine = engine
    }

    func setItem(_ item: [String: Any]?) {
        guard let item, let title = item["title"] as? String else {
            info = [:]
            artworkURL = nil
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        register()
        var next: [String: Any] = [MPMediaItemPropertyTitle: title, MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue]
        if let subtitle = item["subtitle"] as? String { next[MPMediaItemPropertyArtist] = subtitle }
        if let artwork = info[MPMediaItemPropertyArtwork], item["artwork"] as? String == artworkURL {
            next[MPMediaItemPropertyArtwork] = artwork
        }
        info = next
        let center = MPRemoteCommandCenter.shared()
        center.nextTrackCommand.isEnabled = JSON.flag(item["next"]) ?? false
        center.previousTrackCommand.isEnabled = JSON.flag(item["previous"]) ?? false
        if let artwork = item["artwork"] as? String, artwork != artworkURL {
            artworkURL = artwork
            loadArtwork(artwork)
        }
        update(playing: engine.state == .playing)
    }

    func update(playing: Bool) {
        guard !info.isEmpty else { return }
        let now = reading()
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = now.seconds
        // A live channel shows as live, rather than with a bar over what has played.
        info[MPNowPlayingInfoPropertyIsLiveStream] = now.isLive
        info[MPMediaItemPropertyPlaybackDuration] = now.isLive ? nil : now.duration
        info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? now.speed : 0.0
        MPRemoteCommandCenter.shared().changePlaybackPositionCommand.isEnabled = !now.isLive
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
    }

    private func loadArtwork(_ address: String) {
        guard let url = URL(string: address) else { return }
        Task { [weak self] in
            guard let response = try? await URLSession.shared.data(from: url), let image = UIImage(data: response.0) else { return }
            guard let self, self.artworkURL == address, !self.info.isEmpty else { return }
            self.info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
        }
    }

    /// The interval asked for, such as Siri's "skip ahead 2 minutes", or 10 s.
    nonisolated private static func skipMs(_ event: MPRemoteCommandEvent) -> Double {
        guard let interval = (event as? MPSkipIntervalCommandEvent)?.interval, interval.isFinite, interval > 0
        else { return 10_000 }
        return interval * 1000
    }

    private func register() {
        guard !registered else { return }
        registered = true
        let center = MPRemoteCommandCenter.shared()
        let press = { [weak self] (key: [String: Any]) -> MPRemoteCommandHandlerStatus in
            MainActor.assumeIsolated { self?.onKey(key) }
            return .success
        }
        center.playCommand.addTarget { _ in press(["action": "play"]) }
        center.pauseCommand.addTarget { _ in press(["action": "pause"]) }
        center.togglePlayPauseCommand.addTarget { _ in press(["action": "toggle"]) }
        center.stopCommand.addTarget { _ in press(["action": "stop"]) }
        center.nextTrackCommand.addTarget { _ in press(["action": "next"]) }
        center.previousTrackCommand.addTarget { _ in press(["action": "previous"]) }
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipForwardCommand.addTarget { press(["action": "skip", "offset": Self.skipMs($0)]) }
        center.skipBackwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.addTarget { press(["action": "skip", "offset": -Self.skipMs($0)]) }
        center.changePlaybackPositionCommand.addTarget { event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            return press(["action": "seek", "position": event.positionTime * 1000])
        }
    }
}
