import AetherEngineFeatures
import Foundation

/**
 * What plays and how, in the shape the page's statistics take (`player-stats`, which it writes out itself, as it does
 * the Android app's), and in lines for a problem report. Ported from the Apple TV app (`AetherPlayer.stats`, `report`).
 */
@MainActor
enum PlayerReport {
    /// - Parameters:
    ///   - maxChannels: the page's channel cap, which folds a track with more.
    ///   - upscales: the title was loaded with upscaling asked for.
    static func stats(_ engine: AetherEngine, health: PlaybackHealth, maxChannels: Int?, upscales: Bool) -> [String: Any] {
        var stats: [String: Any] = ["engine": "AetherEngine \(AetherEngine.version)"]
        if let codec = engine.sourceVideoCodecName {
            stats["videoMime"] = videoMimes[codec] ?? "video/\(codec)"
            stats["width"] = Int(engine.sourceVideoWidth)
            stats["height"] = Int(engine.sourceVideoHeight)
            if let fps = engine.sourceVideoFrameRate { stats["frameRate"] = JSON.finite(fps) }
            if engine.sourceVideoBitrate > 0 { stats["videoBitrate"] = engine.sourceVideoBitrate }
            switch engine.sourceVideoFormat {
            case .hdr10, .hdr10Plus, .dolbyVision:
                stats["colorTransfer"] = 6
                stats["colorSpace"] = 6
            case .hlg:
                stats["colorTransfer"] = 7
                stats["colorSpace"] = 6
            case .sdr:
                break
            }
            if let decoder = engine.activeVideoDecoder { stats["videoDecoder"] = decoder }
            var route = "\(name(engine.videoRoute)), \(name(engine.videoFormat))"
            if let container = engine.sourceContainerFormat { route += ", from \(container)" }
            if let profile = engine.sourceDVProfile { route = "Dolby Vision profile \(profile) as " + route }
            stats["dolbyVisionRoute"] = route
        }
        if let summary = upscaling(engine, asked: upscales) { stats["upscaling"] = summary }
        let display = AetherEngine.displayCapabilities
        var hdr: [Int] = []
        if display.supportsDolbyVision { hdr.append(1) }
        if display.supportsHDR10 { hdr.append(2) }
        if display.supportsHLG { hdr.append(3) }
        if let playing = hdrType(engine.videoFormat), !hdr.contains(playing) { hdr.append(playing) }
        stats["hdrTypes"] = hdr.sorted()
        if let audio = engine.audioTracks.first(where: { $0.id == engine.activeAudioTrackIndex }) {
            stats["audioMime"] = mime(audio)
            stats["channels"] = audio.channels
            if audio.sampleRate > 0 { stats["sampleRate"] = audio.sampleRate }
            if audio.bitrate > 0 { stats["audioBitrate"] = audio.bitrate }
            stats["audioDecoder"] = engine.activeAudioDecoder ?? name(engine.audioDelivery)
            let object = engine.liveTelemetry?.objectAudio
            if let object {
                stats["objectAudio"] = "\(object.layout.rawValue) bed, \(object.activeObjects) of \(object.objects) objects"
                    + (object.heightChannels > 0 ? ", \(object.heightChannels) height channels" : "")
                stats["outputMime"] = "audio/raw"
                stats["outputChannels"] = object.layout.speakers.count
            } else if engine.audioDelivery == .decoded || bridgesLossless(engine) {
                stats["outputMime"] = "audio/raw"
                stats["outputChannels"] = max(1, min(audio.channels, maxChannels ?? audio.channels))
            }
        }
        if let telemetry = engine.liveTelemetry {
            if let ahead = telemetry.forwardBufferSeconds { stats["bufferedMs"] = JSON.finite(ahead * 1000) }
            if let dropped = telemetry.droppedFrameCount {
                stats["droppedFrames"] = dropped
                // AVPlayer counts the frames it drops, not those it shows: these are estimated from the time played.
                if let fps = engine.sourceVideoFrameRate, fps > 0, fps.isFinite, health.playedSeconds > 0 {
                    stats["renderedFrames"] = max(0, Int((health.playedSeconds * fps).rounded()) - dropped)
                }
            }
        }
        return ["type": "player-stats", "stats": stats, "cpuMs": cpuMs, "atMs": Date().timeIntervalSince1970 * 1000]
    }

    static func lines(_ engine: AetherEngine, health: PlaybackHealth, upscales: Bool) -> [String] {
        var lines = [
            "Route: \(name(engine.videoRoute))",
            "Video: \(engine.sourceVideoCodecName ?? "?") \(engine.sourceVideoWidth)x\(engine.sourceVideoHeight)"
                + (engine.sourceVideoFrameRate.map { String(format: " %.3f fps", $0) } ?? "")
                + ", \(name(engine.sourceVideoFormat))"
                + (engine.sourceDVProfile.map { " (profile \($0))" } ?? "")
                + ", shown as \(name(engine.videoFormat))",
            "Decoder: \(engine.activeVideoDecoder ?? "?")",
        ]
        if let summary = upscaling(engine, asked: upscales) { lines.append("Upscaling: \(summary)") }
        if let audio = engine.audioTracks.first(where: { $0.id == engine.activeAudioTrackIndex }) {
            lines.append("Audio track: \(audio.codec) \(audio.channels) ch" + (audio.profile.map { ", \($0)" } ?? "")
                + (audio.isAtmos ? ", Atmos" : ""))
        }
        lines.append("Audio: \(name(engine.audioDelivery)); \(engine.activeAudioDecoder ?? "no decoder")")
        if let object = engine.liveTelemetry?.objectAudio {
            lines.append("Object audio: \(object.layout.rawValue) bed, \(object.activeObjects) of \(object.objects) objects, "
                + "\(object.heightChannels) height channels")
        }
        return lines + health.lines
    }

    /// What the upscaling did for the video; nil when it wasn't asked for.
    private static func upscaling(_ engine: AetherEngine, asked: Bool) -> String? {
        guard let upscale = engine.activeUpscale else { return asked ? "not used for this video" : nil }
        let size = { (size: CGSize) in "\(Int(size.width))x\(Int(size.height))" }
        let how: String
        switch upscale.scaler {
        case .lineArt: how = "Anime4K line art"
        case .lanczos: how = "Lanczos-3"
        default: how = upscale.mlScale.map { String(format: "super resolution %.0fx", $0) } ?? "Lanczos-3"
        }
        let line = "\(size(upscale.sourceSize)) to \(size(upscale.targetSize)): \(how)"
        return upscale.disabledReason.map { "off (\($0)), was \(line)" } ?? line
    }

    /// The audio bridge delivers FLAC or 24-bit PCM, which come out as PCM.
    private static func bridgesLossless(_ engine: AetherEngine) -> Bool {
        guard engine.audioDelivery == .bridged, let pipeline = engine.activeAudioDecoder else { return false }
        return pipeline.localizedCaseInsensitiveContains("flac") || pipeline.localizedCaseInsensitiveContains("PCM bridge")
    }

    private static let videoMimes = [
        "hevc": "video/hevc", "h264": "video/avc", "av1": "video/av01", "vp9": "video/x-vnd.on2.vp9",
        "vp8": "video/x-vnd.on2.vp8", "mpeg2video": "video/mpeg2", "vc1": "video/wvc1",
    ]

    /// Android's display HDR types, which the page names.
    private static func hdrType(_ format: VideoFormat) -> Int? {
        switch format {
        case .dolbyVision: return 1
        case .hdr10: return 2
        case .hlg: return 3
        case .hdr10Plus: return 4
        case .sdr: return nil
        }
    }

    /// Android's MIME types, as the page reads them; the engine names codecs by libavcodec's decoders.
    private static func mime(_ track: TrackInfo) -> String {
        let profile = track.profile ?? ""
        switch track.codec {
        case "eac3": return track.isAtmos ? "audio/eac3-joc" : "audio/eac3"
        case "ac3": return "audio/ac3"
        case "truehd", "mlp": return "audio/true-hd"
        case "dts", "dca":
            if track.isDTSX || profile.contains("DTS:X") { return "audio/vnd.dts.uhd;profile=p2" }
            return profile.contains("HD") ? "audio/vnd.dts.hd" : "audio/vnd.dts"
        case "aac": return "audio/mp4a-latm"
        case "flac": return "audio/flac"
        case "opus": return "audio/opus"
        case "ac4": return "audio/ac4"
        case "mp3", "mp3float": return "audio/mpeg"
        case "mp2", "mp2float": return "audio/mpeg-L2"
        case "mp1", "mp1float": return "audio/mpeg-L1"
        default: return track.codec.hasPrefix("pcm") ? "audio/raw" : "audio/\(track.codec)"
        }
    }

    private static func name(_ route: VideoRoute) -> String {
        switch route {
        case .remoteBypass: return "AVPlayer on the stream's own HLS"
        case .loopback: return "AVPlayer (FFmpeg remux)"
        case .software: return "software player"
        case .audio: return "audio only"
        case .none: return "no route"
        }
    }

    private static func name(_ format: VideoFormat) -> String {
        switch format {
        case .sdr: return "SDR"
        case .hdr10: return "HDR10"
        case .hdr10Plus: return "HDR10+"
        case .dolbyVision: return "Dolby Vision"
        case .hlg: return "HLG"
        }
    }

    private static func name(_ delivery: AudioDelivery) -> String {
        switch delivery {
        case .streamCopy: return "copied untouched"
        case .bridged: return "re-encoded by the audio bridge"
        case .decoded: return "decoded to PCM"
        case .playerManaged: return "AVPlayer's own"
        case .noAudioInSource: return "the file has no sound"
        case .droppedNoPipeline: return "dropped: no way to play this track"
        case .none: return "none"
        }
    }

    /// The app's CPU time, user and system.
    private static var cpuMs: Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        func ms(_ time: timeval) -> Double { Double(time.tv_sec) * 1000 + Double(time.tv_usec) / 1000 }
        return ms(usage.ru_utime) + ms(usage.ru_stime)
    }
}
