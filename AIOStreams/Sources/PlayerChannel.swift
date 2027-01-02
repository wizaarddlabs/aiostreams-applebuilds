import AetherEngineFeatures
import AVFoundation
import Combine
import UIKit

/// Carries the page's `player-*` and `now-playing` messages to AetherEngine and the engine's
/// reports back, in the shapes the desktop app's `core/src/playback.rs` reads and writes.
@MainActor
final class PlayerChannel {
    let engine: AetherEngine
    private let send: ([String: Any]) -> Void
    private let overlay: SubtitleOverlayView
    private let thumbnails: ThumbnailStore
    private let nowPlaying: NowPlaying
    /// The file's own subtitles, as they're picked in the player.
    private var picker: SubtitlePicker!
    /// The lines of the file's own subtitles, for the page's sync.
    private var lines: SubtitleLines!
    /// Shows the video beneath the page, or hides it once nothing plays.
    var showVideo: (Bool) -> Void = { _ in }
    /// A title loaded or stopped, which changes whether Picture in Picture can be offered.
    var mediaChanged: () -> Void = {}

    /// A title is loaded and hasn't ended.
    var hasMedia: Bool { loadedURL != nil && !ended }
    /// A trailer the page plays behind itself.
    var playsTrailer: Bool { JSON.flag(lastLoad?["trailer"]) == true }
    /// The style the page chose, which the Picture in Picture window's captions follow.
    var subtitleLook: SubtitleLook { overlay.look }

    /// The page's Picture in Picture switch for leaving the app: whether the window opens by itself.
    var leavingChanged: (_ pictureInPicture: Bool) -> Void = { _ in }
    /// Whether the Picture in Picture window has the video, or is taking it.
    var inPictureInPicture: () -> Bool = { false }
    /// An AirPlay receiver shows the video, which goes on as the phone locks or the app leaves.
    var onReceiver: () -> Bool = { false }
    /// The page's Play in the background: the sound goes on with the app away or the screen off.
    private var playsInBackground = false

    /// The window's own close button pauses, as other apps' do.
    func pauseFromPictureInPicture() { change(["paused": true]) }

    private var bag = Set<AnyCancellable>()
    private var loadTask: Task<Void, Never>?
    private var generation = 0
    /// The url the page asked for, exactly as it sent it, which its thumbnails name.
    private var loadedURL: String?
    /// The headers the title loaded with, which reading its subtitle index needs too.
    private var loadedHeaders: [String: String] = [:]
    /// The page's last load, which a source that fabricates byte ranges is loaded again from.
    private var lastLoad: [String: Any]?
    /// A catch-up archive read straight through, and how far into the programme the session
    /// playing it starts: the page's positions are the programme's, the engine's from that start.
    private var archive: Timeshift?
    private var archiveOffset: Double = 0
    /// Seek bar pictures past what the session holds, from a reader of their own on the same
    /// source, as the official apps make theirs over a second connection. Not for live or a
    /// catch-up archive, which can't be read from anywhere but their start.
    private var frames: FrameExtractor?
    private var framesAllowed = false
    /// The web app's Sound settings as the page sent them: the channel cap, dialogue boost, night mode
    /// and binaural.
    private var askedShaping = AudioShaping()
    /// What the engine shapes with: `askedShaping`, with binaural only where the output takes it
    /// (`BinauralOutput`).
    private var shaping = AudioShaping()
    /// Where the sound goes, for binaural: the last read (`readOutput`), never read on the main thread.
    private var output = BinauralOutput.unread
    /// The output last logged for binaural, so each change is logged once; nil with binaural not asked.
    private var loggedOutput: BinauralOutput?
    /// The page's Dolby Vision switch: off plays a Dolby Vision video as its HDR10 / HLG base layer.
    private var dolbyVision = true
    /// The page's Dolby Vision profile 7 FEL switch, sent only as on with Dolby Vision on too. Off until the
    /// page says, as its own default is.
    private var dolbyVisionFel = false
    /// The page's TrueHD Atmos and DTS:X heights switch.
    private var objectAudio = true
    /// The page's Hardware decoding switch: off decodes on the engine's software player.
    private var hardwareDecoding = true
    /// The page's Live TV rewind: how far back a live channel is kept, in minutes, read at the next live
    /// load; 0 keeps none. A half hour until the page says, as its own default is.
    private var liveRewindMinutes: Double = 30
    /// The page's Software player cache: where the engine's software player keeps the packets it has read
    /// ahead and played, read at the next load. Automatic is a disk store on iOS, as the engine's default is.
    private var softwarePacketCache: SoftwarePacketCacheStorage = .automatic
    /// Whether the software player keeps the file's packets in memory, for the report.
    private var openedInMemory = false
    /// The video's time from AVPlayer itself, for the subtitles the page draws.
    private let pictureClock: PictureClock
    /// The live channel playing was loaded with a rewind window (`liveRewindMinutes` wasn't 0).
    private var rewindsLive = false
    /// A live channel's rewind window, in whole seconds, as the page was last told (`liveRangeChanged`).
    private var lastLiveRange: (start: Int, end: Int)?
    /// Asked for a live channel's rewind history: more than any iPhone or iPad holds, so only the engine's
    /// quarter of the free space bounds it, as on the Apple TV. 1 TiB rather than Int.max, so nothing the
    /// engine adds to it can overflow.
    private static let liveRewindByteBudget = 1 << 40
    private var indexTask: Task<[SubtitleIndex.Timeline]?, Never>?
    private var wantsPaused = false
    private var volume: Double = 1
    private var muted = false
    private var speed: Double = 1
    /// The page's audio delay in seconds, which each load goes with: the engine takes a load's own for the video.
    private var audioDelay: Double = 0
    /// The video is playing, not paused, buffering, loading or seeking (`SubtitleOverlayView.setPlaying`).
    private var subtitlesPlaying = false
    private var ended = false
    private var restarted = false
    private var lastStatus: Int?
    private var subtitleFiles = 0
    /// The subtitle the app picked for the video itself (`pickSubtitle`), put back as the page's own is.
    private var ownSubtitle: Int?
    /// The subtitle tracks and the active one when the app last picked, so it picks again only on a change.
    private var lastPickedOver: (tracks: Int, active: Int?)?
    /**
     * The live channel is loading, or playing, again on AVPlayer (`LoadOptions.nativeRemoteHLS`), as the engine's
     * own reader identified none of its audio and played it silent (`loadsOnAVPlayer`), so it isn't again.
     */
    private var liveOnAVPlayer = false
    /// Whether the address about to load is a live playlist is being asked (`LiveHLS`): what the engine says
    /// meanwhile is still the last video's.
    private var askingLive = false
    /// Where the page seeked to meanwhile, in seconds, as the engine has nothing loading to keep it for; and as a
    /// catch-up first loads, which refuses it where it can only be read straight through.
    private var askedStart: Double?
    /// The app's own pause and play of a channel that started frozen is under way (`nudgeFrozenLiveStart`),
    /// which the page isn't told of.
    private var nudging = false
    /// Where the page's skips end, in seconds (`applySkipLandings`).
    private var skipEnds: [Double] = []
    /// The next episode's first bytes, being fetched (`warmNext`).
    private var warming: Task<Void, Never>?
    /// The video's buffer, stalls, dropped frames and time played, for its statistics and the report.
    private var health = PlaybackHealth()
    /// The title the page shows, and the one it showed first once this video had loaded, which names it in its
    /// report: moving on, the page names the next video before it loads it.
    private var title: String?
    private var loadedTitle: String?
    /// The last video's report as it stopped, ended or failed, until the app quits.
    private var lastVideo: [String]?
    /// A YouTube trailer's original audio, picked as its item comes.
    private let trailerAudio = TrailerAudio()
    /// AVPlayer's own subtitle lines, read for the overlay.
    private lazy var captions = NativeCaptions { [weak self] cues in
        // Not over an added subtitle's, which the engine lists: AVPlayer has no lines of its own then. Nor once
        // they're off, which AVPlayer takes a moment to hear: a line lasts until the next, and there'd be none.
        guard let self, self.readsCaptions, self.engine.activeSubtitleTrackIndex != nil,
              self.engine.subtitleCues.isEmpty else { return }
        self.overlay.setCues(cues)
    }
    private var thumbnailBusy = false
    /// A picture asked for, by the second, the one showing then, when it was asked, and the tries that gave none.
    private typealias ThumbnailAsk = (url: String, second: Int, showingMs: Double?, at: CFTimeInterval, tries: Int)
    /// The newest one not made yet.
    private var wantedThumbnail: ThumbnailAsk?
    /// Whether this video has given a picture yet, the tries that gave none before it did and when the first was, and
    /// if it was found to have none (`retryThumbnail`).
    private var madeThumbnail = false
    private var thumbnailMisses = 0
    private var firstThumbnailMiss: CFTimeInterval?
    private var hasNoThumbnails = false
    /// Tries the newest again (`retryThumbnail`).
    private var thumbnailRetry: DispatchWorkItem?
    /// The second last asked for, answered or not.
    private var newestThumbnail: Int?
    /// Closes the pictures' own reader once none is asked for (`keepFramesOpen`).
    private var framesIdle: DispatchWorkItem?

    // MARK: The video going on across loads

    /// The address the page asked for, which its thumbnails name. A catch-up reads other addresses of the
    /// same programme as it's asked for again from later minutes (`loadedURL`).
    private var pageURL: String?
    /**
     * Subtitles the page added, in order: added again after a reopened load, as the engine forgets them with
     * each load. `pageID` is the id the page knows the track by, which stays; `engineID` is the engine's for
     * it now, which a reopened load can change, the engine numbering them afresh. As on the Apple TV.
     */
    private struct AddedSubtitle {
        let pageID: Int
        var engineID: Int
        let track: ExternalSubtitleTrack
        /// The address the page named it by, for a server's subtitle; none for a file the user added.
        let url: String?
    }
    private var addedSubtitles: [AddedSubtitle] = []
    /// Puts the subtitle picked on an AirPlay receiver.
    private var receiverSubtitles: ReceiverSubtitles!
    /// A video the engine can load again where it is, whose added subtitles run on its own time: not a channel,
    /// nor a catch-up, whose archive can start later than the programme.
    private var reloadsInPlace: Bool {
        hasMedia && loadedThisLoad && !holding && !engine.isLive && archive == nil && !readsStraight
    }
    /// The id the next added subtitle is known to the page by: the engine's own, until a reopened load.
    private var nextAddedPageID = AetherEngine.externalSubtitleTrackIDBase
    /// The page's own audio pick, by the engine's id for it (its stream's index), put back after a reopened load,
    /// and its language, for where the index isn't there.
    private var pageAudio: Int?
    private var pageAudioLanguage: String?
    private enum SubtitlePick { case off, track(Int) }
    /// The page's own subtitle pick, in its ids; nil while it hasn't picked one.
    private var pageSubtitle: SubtitlePick?
    /**
     * The load under way picks up the same video at another place: a catch-up asked for again from another
     * minute of its archive, for a seek outside what its read holds, after its stream broke off, or as the
     * app comes back. The page sees the video go on, not a new one: no `loaded` again, and its picks and
     * added subtitles stay, put back on the new load (`restorePicks`).
     */
    private var reopenedLoad = false
    /// The page has heard `loaded` for this video, so a reopened load doesn't send it again.
    private var pageHeardLoaded = false
    /// The reopened load hasn't put the page's picks back yet: the engine's reports of its tracks and picks,
    /// which start empty with the load, don't reach the page meanwhile.
    private var restoringPicks = false
    /// The load under way has loaded.
    private var loadedThisLoad = false
    /// Where in the programme the page sees the video: held while a reopened load opens and lands.
    private var shownSeconds: Double = 0
    /// Where in the address now playing the load lands once its read holds it (`land(within:)`).
    private var landWithin: Double?
    /**
     * A catch-up asked for from the minute a place falls in waits paused, the page seeing buffering, until it
     * has landed on that place, rather than playing the minute's start before it, its position jumping back
     * and on again. As on the Apple TV.
     */
    private var landingHold = false
    /// The landing under way, which a newer seek, load or stop drops.
    private var landing = 0
    /// A seek the engine was asked for on a catch-up, which a refusal asks the archive again for.
    private var archiveSeek: Double?

    /// The page goes on seeing the video where it was, buffering: a reopened load that hasn't loaded or
    /// landed yet, a load landing, or a retry waiting (`recoverCatchUp`).
    private var holding: Bool {
        landingHold || (reopenedLoad && !loadedThisLoad) || recoveryWait != nil
    }

    /// A catch-up read straight through from its archive, which the engine can't reload partway or switch
    /// the audio of: the app asks its archive again from a minute instead.
    private var catchUpReadsStraight: Bool {
        archive != nil && readsStraight && loadedURL != nil && !ended && !engine.isLive
    }

    /// The video is read straight through from its start: the page or a reload asked for it so, or the engine
    /// found it can only be (a forward-only source it promotes itself).
    private var readsStraight: Bool {
        JSON.flag(lastLoad?["sequential"]) == true || foundStraight || engine.isSequentialOrigin
    }
    /// The engine found the video playing can only be read straight through, kept for the video: the engine
    /// forgets it as its session goes, a break's included.
    private var foundStraight = false

    /// The page's length for the video, which a catch-up's seek bar runs over whichever minute its address
    /// now starts at.
    private var pageLength: Double?

    /// The length the page is told: a catch-up's whole programme, wherever its address now starts.
    private func shownDuration(_ duration: Double) -> Double {
        guard let archive else { return duration }
        return pageLength ?? archive.length
    }

    // MARK: A catch-up's breaks

    /**
     * A catch-up whose read broke off, asked for again (`recoverCatchUp`). A straight read can't pick up at a
     * byte, so the engine leaves the recovery to the app. Cleared by a new programme and by the page's seeks.
     * Ported from the Apple TV app.
     */
    private enum CatchUpFailure: Equatable { case noAnswer, status, refused }
    private struct CatchUpRecovery {
        /// Where in the programme the last retry asked to play from.
        var seconds: Double
        /// Where in the programme the stream broke: how far the read had got, ahead of the playhead by up to
        /// what it buffers. A retry that breaks there again is the archive's damage, which is skipped past.
        var breakAt: Double
        /// Minutes skipped in a row, past stretches of the archive that broke again where they had.
        var skips: Int
        /// Tries in a row at `seconds` that showed no picture.
        var tries: Int
        /// Retries that broke again at `breakAt`: one is still taken for the network, as a retry refills its
        /// read to about where the last one stopped whether or not the archive is damaged there.
        var repeats = 0
        /// The last failure's kind, so each kind's try limit counts only consecutive failures of that kind.
        var failure: CatchUpFailure = .noAnswer
    }
    private var catchUpRecovery: CatchUpRecovery?
    /// A retry waiting before it asks the archive again (`catchUpBackoff`), which a seek, a load or a stop drops.
    private var recoveryWait: Task<Void, Never>?
    /// A retry that came due while the app was in the background, made as it comes back (`cameBack`).
    private var retryOnReturn: Double?
    /// The catch-up playing showed a picture, so a failure is its stream breaking off, not an archive that isn't there.
    private var catchUpPlayed = false
    /// The archive sent media for the load under way (a picture, or its read grew), so a failure after it is
    /// its stream breaking again rather than no answer.
    private var mediaSinceReopen = false
    /// How far into the programme this load's read got, the playhead or the buffer, whichever is further:
    /// kept as it goes (`noteReached`), as the engine's clock may be reset by the time a failure is reported.
    private var attemptReached: Double = 0
    /// A catch-up read straight through: a minute ahead (`LoadOptions.forwardBufferSegments`), as on the Apple TV.
    private static let catchUpWindowSegments = 15
    /// Any other video on Wi-Fi: ten minutes ahead, in 4 s segments, on disk, as on the Apple TV. The engine's own is
    /// about 40 s, a few hundred MB of a remux, which one slow stretch of the source uses up.
    private static let windowSegments = 150
    /// Room for those ten minutes, about 6 GB of an 80 Mbit/s remux, which the engine's own 2 GiB hasn't, and never more
    /// than its quarter of the free space. Bounded, unlike the Apple TV's: the engine keeps what's been watched too,
    /// for seeking back, as long as there is room, and a phone has better uses for a quarter of its space.
    private static let windowBytes = 8 << 30
    /// Tries at one place the panel answered with an error status before the minute is skipped.
    private static let catchUpStatusTries = 2
    /// Tries at one place the panel refused (401, 403, a metered 429) before the failure goes to the page: a
    /// panel at its connection limit refuses while it still counts the connection that just broke.
    private static let catchUpRefusedTries = 3
    /// Minutes skipped before the failure goes to the page.
    private static let catchUpSkips = 4
    /// Opens tried at one place with no answer from the panel before the failure goes to the page: about 30 s
    /// of waits between them.
    private static let catchUpTries = 5
    /// A break no further on than this from the last one is the same stretch breaking again.
    private static let catchUpProgressSeconds: Double = 5
    /// The wait before try `n` at one place: 1 s before the first, so a panel can let go of the connection that
    /// broke, then 2, 4, 8 and 16 s.
    private static func catchUpBackoff(_ tries: Int) -> TimeInterval {
        tries <= 1 ? 1 : min(16, pow(2, Double(tries - 1)))
    }
    /// The programme's breaks, for the diagnostics: how many, the minutes skipped, and the last few.
    private var catchUpBreaks = 0
    private var catchUpSkippedMinutes = 0
    private var catchUpBreakLog: [String] = []

    init(engine: AetherEngine, overlay: SubtitleOverlayView, thumbnails: ThumbnailStore, send: @escaping ([String: Any]) -> Void) {
        self.engine = engine
        self.overlay = overlay
        self.thumbnails = thumbnails
        self.send = send
        pictureClock = PictureClock(engine: engine)
        // The video is in a bare AVPlayerLayer, with no AVKit view to turn the sound on: the engine does, just before it
        // plays and as an interruption ends, in order with what it let go of as the last video stopped (AE#1110).
        engine.nativeAudioSessionActivationEnabled = true
        nowPlaying = NowPlaying(engine: engine)
        nowPlaying.onKey = { [weak self] key in self?.send(["type": "media-key", "key": key]) }
        nowPlaying.reading = { [weak self] in self?.nowPlayingReading ?? .init() }
        picker = SubtitlePicker(
            engine: engine,
            lines: { [weak self] in await self?.subtitleTimelines()?[$0] },
            isOpen: { [weak self] in self?.hasMedia == true },
            isCatchUp: { [weak self] in self?.archive != nil },
            note: { AppLog.info("subtitles", $0) }
        )
        lines = SubtitleLines(
            engine: engine,
            indexed: { [weak self] in await self?.subtitleTimelines()?[$0] },
            isCatchUp: { [weak self] in self?.archive != nil },
            offset: { [weak self] in self?.archiveOffset ?? 0 },
            changed: { [weak self] in self?.applySubtitleReach() },
            note: { AppLog.info("subtitles", "sync: \($0)") }
        )
        receiverSubtitles = ReceiverSubtitles(
            engine: engine,
            onReceiver: { [weak self] in self?.onReceiver() == true },
            reloads: { [weak self] in self?.reloadsInPlace == true },
            note: { AppLog.info("airplay", $0) }
        )
        pictureClock.changed = { [weak self] in self?.overlay.clockMoved() }
        overlay.exactTime = { [weak self] playing in self?.overlayReading(playing: playing) }
        observe()
        overlay.page.send = send
        engine.$activeSubtitleTrackIndex.map { _ in () }.merge(with: engine.$subtitleTracks.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.applySubtitleReach() }
            .store(in: &bag)
        applySubtitleReach()
        EngineHost.shared.playsAway = { [weak self] in self?.playsAway == true }
        EngineHost.shared.moved = { [weak self] address in self?.streamMoved(address) }
        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { _ in EngineHost.shared.setNeeded(true) }
            .store(in: &bag)
        // The engine loses a subtitle picked while it opens the file again, as it does to change the audio.
        engine.$state.map { $0 == .loading }.removeDuplicates().filter { !$0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.keepSubtitle() }
            .store(in: &bag)
    }

    /**
     * How far from the video the subtitles are shown, for the engine. Told that they can come early, it reads
     * the file a second time for them, which on a remote MKV is the whole video again. For pictures, as
     * Blu-ray's, that's asked for only with a delay past the 15 s it decodes ahead anyway: without it the engine
     * still reads the few seconds around each seek. For text it doesn't, and a line, or an ASS sign, that began
     * before the place a seek lands on would be missing, so text keeps the second read, as the engine has it.
     * A later delay needs only what was kept.
     */
    private func applySubtitleReach() {
        let delay = overlay.delay
        // The one shown, and the one the page's subtitle sync reads the lines of; not the latter on a catch-up,
        // whose panel may refuse the second read: its lines come as the video's own read passes them.
        let synced = archive == nil ? lines.track : nil
        let isText = engine.subtitleTracks.contains {
            !$0.isExternal && ($0.id == engine.activeSubtitleTrackIndex || $0.id == synced) && !SubtitleCodec.isPicture($0.codec)
        }
        let early = isText ? 60 : delay < -10 ? min(5 - delay, 60) : 0, late = max(60, delay + 5)
        if engine.maximumSubtitleAdvanceSeconds != early { engine.maximumSubtitleAdvanceSeconds = early }
        if engine.maximumSubtitleDelaySeconds != late { engine.maximumSubtitleDelaySeconds = late }
    }

    /// The page's subtitle pick again, where a load of the engine's own dropped it.
    private func keepSubtitle() {
        guard loadedURL != nil, !ended, loadedThisLoad, !restoringPicks else { return }
        switch pageSubtitle {
        case .track(let id)?:
            let index = engineSubtitleID(id)
            guard engine.activeSubtitleTrackIndex != index,
                  engine.subtitleTracks.contains(where: { $0.id == index }) else { return }
            AppLog.info("player", "subtitle \(id) picked again, dropped as the file was opened again")
            engine.selectSubtitleTrack(index: index)
        case .off?:
            if engine.activeSubtitleTrackIndex != nil { engine.clearSubtitle() }
        case nil:
            // The one the app picked itself (`pickSubtitle`).
            guard let index = ownSubtitle, engine.activeSubtitleTrackIndex == nil,
                  engine.subtitleTracks.contains(where: { $0.id == index }) else { return }
            engine.selectSubtitleTrack(index: index)
        }
    }

    // MARK: - From the engine

    private func observe() {
        // Headphones in or out, AirPods connected, AirPlay picked, Spatial Audio turned on or off (which posts no
        // route change): binaural follows the output. Read again on coming back too, as a route can change
        // unannounced while the app is suspended. Posted on any thread, so taken up on the main queue.
        Publishers.MergeMany([
            AVAudioSession.routeChangeNotification,
            AVAudioSession.spatialPlaybackCapabilitiesChangedNotification,
            AVAudioSession.renderingModeChangeNotification,
            AVAudioSession.renderingCapabilitiesChangeNotification,
        ].map { NotificationCenter.default.publisher(for: $0) })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.readOutput() }
            .store(in: &bag)
        readOutput()
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.wentAway() }
            .store(in: &bag)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.cameBack()
                self?.readOutput()
                EngineHost.shared.inFront()
            }
            .store(in: &bag)
        engine.$state
            .sink { [weak self] state in self?.stateChanged(state) }
            .store(in: &bag)
        engine.$isBuffering.removeDuplicates()
            .sink { [weak self] buffering in
                guard let self, !self.askingLive else { return }
                // Held, the page goes on seeing buffering until the video plays where it asked.
                self.state(["buffering": buffering || self.holding])
                // Waiting for data mid-play; a seek and a load wait too, by design.
                if buffering, self.hasMedia, self.engine.hasFirstFrameReadyForDisplay, !self.engine.isSeeking,
                   self.engine.state == .playing || self.engine.state == .paused {
                    self.health.stalled(position: self.engine.currentTime + self.archiveOffset,
                                        softwareRoute: self.engine.videoRoute == .software,
                                        inMemory: self.openedInMemory,
                                        producerSlow: VideoEngineLog.producerSlow(since: self.health.startedAt),
                                        objectAudio: self.engine.liveTelemetry?.objectAudio != nil)
                }
            }
            .store(in: &bag)
        engine.diagnostics.$liveTelemetry
            .compactMap { $0 }
            .sink { [weak self] telemetry in
                guard let self, self.hasMedia else { return }
                self.health.record(telemetry, playing: self.engine.state == .playing && !self.engine.isBuffering,
                                   at: ProcessInfo.processInfo.systemUptime)
            }
            .store(in: &bag)
        engine.$isSeeking.removeDuplicates()
            .sink { [weak self] seeking in
                guard let self else { return }
                self.state(["seeking": seeking])
                // mpv's playback-restart: the picture shows from the new place.
                if !seeking, self.restarted { self.event("restart") }
            }
            .store(in: &bag)
        engine.$duration.removeDuplicates()
            .sink { [weak self] duration in
                guard let self, duration > 0 else { return }
                self.state(["durationMs": JSON.finite(self.shownDuration(duration) * 1000)])
            }
            .store(in: &bag)
        engine.clock.$currentTime
            .sink { [weak self] seconds in self?.positionChanged(seconds) }
            .store(in: &bag)
        engine.$residentRanges
            .throttle(for: .seconds(1), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] ranges in
                guard let self else { return }
                self.noteReached()
                let shift = self.archiveOffset
                self.state(["buffered": ranges.map { ["startMs": JSON.finite(($0.lowerBound + shift) * 1000), "endMs": JSON.finite(($0.upperBound + shift) * 1000)] }])
            }
            .store(in: &bag)
        Publishers.CombineLatest(engine.$audioTracks, engine.$subtitleTracks)
            .debounce(for: .milliseconds(50), scheduler: RunLoop.main)
            .sink { [weak self] _, _ in
                guard let self, !self.restoringPicks else { return }
                self.repickLateSubtitle()
                self.sendTracks()
            }
            .store(in: &bag)
        // AVPlayer's own pick, by the system's caption settings, on a stream it reads itself.
        engine.$activeSubtitleTrackIndex.dropFirst().removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.repickLateSubtitle() }
            .store(in: &bag)
        // A stream whose subtitles AVPlayer would draw itself: its lines are read off the item and
        // drawn in the overlay, in the page's style, AVPlayer's own rendering held back.
        // Only there: elsewhere AVPlayer's rendering is what Picture in Picture shows.
        Publishers.CombineLatest(engine.$currentAVPlayerItem, engine.$videoRoute)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in
                guard let self else { return }
                self.attachCaptions()
                self.trailerAudio.follow(self.engine.currentAVPlayerItem, address: self.lastLoad?["url"] as? String)
            }
            .store(in: &bag)
        // A reopened load's picks reach the page once they're put back (`restorePicks`).
        engine.$activeAudioTrackIndex.removeDuplicates()
            .sink { [weak self] index in
                guard let self, !self.restoringPicks else { return }
                self.state(["audio": JSON.id(index)])
            }
            .store(in: &bag)
        engine.$activeSubtitleTrackIndex.removeDuplicates()
            .sink { [weak self] index in
                guard let self else { return }
                // `@Published` tells before it stores, so the overlay's clock is told which track it's for.
                self.setOverlayTime(self.engine.clock.sourceTime, active: index)
                guard !self.restoringPicks, !self.picker.reselecting else { return }
                self.state(["subtitle": JSON.id(index.map { self.pageSubtitleID($0) })])
            }
            .store(in: &bag)
        // The list it's about to hold: `@Published` tells before it stores the value, so reading
        // `engine.mediaChapters` here gave the old list, which for a new file was the empty one, and the
        // page never got the file's chapters (no Chapters button, no marks on the seek bar).
        engine.$mediaChapters
            .sink { [weak self] chapters in self?.sendChapters(chapters) }
            .store(in: &bag)
        engine.$subtitleCues
            .sink { [weak self] cues in self?.overlay.setCues(cues) }
            .store(in: &bag)
        overlay.follow(engine, into: &bag)
        engine.clock.$sourceTime
            .sink { [weak self] seconds in self?.setOverlayTime(seconds) }
            .store(in: &bag)
        // The clock is read about every 0.1 s: while the video plays, the overlay runs its time on between them.
        // A seek takes the engine back to `.playing` before it has landed, with `isSeeking` still set: the
        // picture is frozen then, and the subtitles from before the seek mustn't run on over it.
        Publishers.CombineLatest3(engine.$state, engine.$isBuffering, engine.$isSeeking)
            .sink { [weak self] state, buffering, seeking in
                self?.subtitlesPlaying = state == .playing && !buffering && !seeking
                self?.applySubtitleRate()
            }
            .store(in: &bag)
        engine.seekEvents
            .sink { [weak self] event in self?.archiveSeekEvent(event) }
            .store(in: &bag)
        engine.$isSequentialOrigin.removeDuplicates()
            .sink { [weak self] straight in
                guard let self, straight, self.loadedURL != nil else { return }
                self.foundStraight = true
            }
            .store(in: &bag)
        engine.clock.$seekableLiveRange
            .sink { [weak self] range in self?.liveRangeChanged(range) }
            .store(in: &bag)
        Publishers.CombineLatest(engine.$sourceVideoWidth, engine.$sourceVideoHeight)
            .sink { [weak self] width, height in
                guard let self else { return }
                let aspect = self.engine.sourceVideoPixelAspectRatio
                self.overlay.videoSize = CGSize(width: Double(width) * (aspect > 0 ? aspect : 1), height: Double(height))
            }
            .store(in: &bag)
        engine.$hasFirstFrameReadyForDisplay.removeDuplicates()
            .sink { [weak self] ready in
                guard let self, ready else { return }
                // A picture ready is the archive answering, held to land or not.
                if self.loadedURL != nil {
                    self.catchUpPlayed = true
                    self.mediaSinceReopen = true
                }
                guard !self.restarted else { return }
                self.restarted = true
                self.event("restart")
            }
            .store(in: &bag)
        engine.sourceAuthorizationRefused
            .sink { [weak self] status in self?.lastStatus = status }
            .store(in: &bag)
    }

    /// AVPlayer's lines are the overlay's to draw: a stream it reads itself, but not in the Picture in Picture
    /// window, where the overlay can't go and AVPlayer draws them.
    private var readsCaptions: Bool { engine.videoRoute == .remoteBypass && !engine.pictureInPictureActive }

    private func attachCaptions() {
        captions.attach(to: readsCaptions ? engine.currentAVPlayerItem : nil)
    }

    /// The Picture in Picture window opened or closed.
    func windowChanged() {
        // A line read before the window took the video would still be there as it comes back; an added subtitle's
        // stay, as the engine lists them once.
        if engine.pictureInPictureActive, engine.videoRoute == .remoteBypass { overlay.setCues(engine.subtitleCues) }
        attachCaptions()
    }

    /**
     * Only a video playing, paused or seeking moves its place: the clock is reset on the way to an error, which
     * would otherwise reach the page as the start, and be where a catch-up's retry goes on from. The page hears of
     * it four times a second, the last one before it's told that the video ended or went (`flushPosition`).
     */
    private func positionChanged(_ seconds: Double) {
        guard loadedURL != nil, !askingLive else { return }
        noteReached()
        switch engine.state {
        case .playing, .paused, .seeking: break
        default: return
        }
        // Held, the page keeps the place it asked for: the load's clock starts at the minute's start.
        guard !holding else { return }
        shownSeconds = seconds + archiveOffset
        let wait = Self.positionInterval - (ProcessInfo.processInfo.systemUptime - positionSentAt)
        guard wait > 0 else { return sendPosition() }
        guard !positionHeld else { return }
        positionHeld = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            MainActor.assumeIsolated { self?.flushPosition() }
        }
    }

    private var positionHeld = false
    private var positionSentAt: TimeInterval = 0
    private static let positionInterval: TimeInterval = 0.25

    private func flushPosition() { if positionHeld { sendPosition() } }

    private func sendPosition() {
        positionHeld = false
        positionSentAt = ProcessInfo.processInfo.systemUptime
        state(["positionMs": JSON.finite(shownSeconds * 1000)])
    }

    private func stateChanged(_ state: PlaybackState) {
        guard !askingLive else { return }
        // The app's own pause and play of a channel that started frozen.
        if nudging, state == .paused || state == .playing { return }
        switch state {
        case .idle:
            // A reopened load replacing the session, or a retry waiting: the same video going on.
            guard !holding else { break }
            flushPosition()
            self.state(["idle": true, "paused": wantsPaused])
        case .loading:
            self.state(["idle": false])
        case .playing:
            self.state(["idle": false, "paused": false])
        case .paused:
            // Held paused to land, the page sees buffering, not a pause.
            guard !holding else { break }
            self.state(["idle": false, "paused": true])
        case .seeking:
            break
        case .ended:
            // A catch-up of a programme still on air reads on in its archive rather than ending.
            if readOnInArchive() { return }
            end("eof", error: nil)
        case .error(let message):
            if waitsForStream() { return }
            if loadSequentially() { return }
            if loadAsLive(message) { return }
            if recoverCatchUp(message) { return }
            end("error", error: message)
        @unknown default:
            break
        }
        nowPlaying.update(playing: state == .playing)
        followAway()
    }

    /// What the lock screen shows of the video: a catch-up's place in its whole programme, wherever the address
    /// now playing starts, and a live channel as one.
    private var nowPlayingReading: NowPlaying.Reading {
        guard hasMedia else { return .init() }
        return .init(seconds: holding || askingLive ? shownSeconds : engine.currentTime + archiveOffset,
                     duration: engine.duration > 0 ? shownDuration(engine.duration) : nil,
                     isLive: engine.isLive, speed: shownSpeed)
    }

    /// The speed the video plays at: the page's, up to the engine's most.
    private var shownSpeed: Double { min(speed, Double(engine.maxSupportedRate)) }

    // MARK: - Away from the app

    /// When the app left the screen with a title loaded, and where that title was.
    private var away: (since: Date, at: Double)?
    /// Where coming back loaded the title again from, which holds until that load has played.
    private var reopenedFrom: Double?

    private func wentAway() {
        away = hasMedia ? (Date(), engine.currentTime) : nil
        followAway()
        // Leaving pauses, as in the Android app, unless the Picture in Picture window takes the
        // video, an AirPlay receiver shows it or Play in the background is on. The window starts as
        // the app leaves, so it's looked for a moment later.
        guard hasMedia, !playsInBackground, !onReceiver() else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.hasMedia, !self.playsInBackground, !self.inPictureInPicture(), !self.onReceiver(),
                  UIApplication.shared.applicationState != .active, self.engine.state == .playing else { return }
            AppLog.info("player", "left the app: paused, as Play in the background is off")
            self.change(["paused": true])
        }
    }

    /// The video went onto an AirPlay receiver, or came back from one, which off the screen stops what only the
    /// receiver kept going: it would play on aloud from a locked phone.
    func receiverChanged(_ on: Bool) {
        followAway()
        if on {
            receiverSubtitles.receiverPicked()
        } else if !inPictureInPicture() {
            engine.setNativeSubtitleRendering(false)
        }
        guard !on, hasMedia, !playsInBackground, !inPictureInPicture(),
              UIApplication.shared.applicationState == .background, !wantsPaused else { return }
        AppLog.info("player", "the AirPlay receiver went with the app away: paused, as Play in the background is off")
        change(["paused": true])
    }

    /// Back in the app. A paused title, or a playing one the engine doesn't keep for its sound, is
    /// released in the background (AetherEngine's background behaviour), and the engine says so: it's
    /// loaded again where it was and waits paused, as the TV apps do. Without this it stayed on its
    /// spinner until it was replayed from the page.
    private func cameBack() {
        let away = self.away
        self.away = nil
        // A catch-up's retry that came due in the background (`recoverCatchUp`), made now.
        if let seconds = retryOnReturn {
            retryOnReturn = nil
            guard archive != nil, loadedURL != nil, !ended else { return }
            AppLog.info("player", "back from the background: the catch-up's retry from \(Int(seconds))s")
            reopenArchive(at: seconds)
            return
        }
        guard hasMedia else { return }
        // A torrent's or usenet release's stream, whose engine stopped while the app was away: it's loaded
        // where it is now, or as it's open again.
        if let loaded = streamLoaded, let away, loaded > away.since, !loadedThisLoad { return }
        if let page = pageURL, EngineHost.shared.isMoving(page) || EngineHost.shared.current(page) != loadedURL,
           archive == nil {
            if engine.state != .playing { wantsPaused = true }
            if !waitsForStream(at: away?.at) { reopen(at: away?.at) }
            return
        }
        if engine.needsForegroundVideoRestore {
            // A catch-up read straight through can't be reloaded where it is: its archive again from here.
            if catchUpReadsStraight {
                AppLog.info("player", "back from the background: the catch-up's archive again from \(Int(shownSeconds))s")
                wantsPaused = true
                reopenArchive(at: shownSeconds)
                return
            }
            let generation = self.generation
            AppLog.info("player", "back from the background: restoring at \(Int(engine.currentTime + archiveOffset))s")
            wantsPaused = true
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.engine.reloadAtCurrentPosition()
                    guard generation == self.generation else { return }
                    self.engine.pause()
                } catch {
                    guard generation == self.generation, self.hasMedia else { return }
                    AppLog.warn("player", "restore failed (\(error.localizedDescription)); opening again")
                    self.reopen(at: away?.at)
                }
            }
            return
        }
        // iOS suspends an app that isn't playing in the background or in Picture in Picture, and
        // the stream's connections don't outlive that. A title that stood still while the app was
        // away a while is loaded again where it was, as replaying it from the page would.
        guard let away else { return }
        let gone = Date().timeIntervalSince(away.since)
        guard gone >= 20 else { return }
        // Playing on in the background or in the window, it kept up.
        guard engine.currentTime - away.at < gone / 2 else { return }
        if engine.state != .playing { wantsPaused = true }
        AppLog.info("player", "back after \(Int(gone))s with the title still")
        reopen(at: away.at)
    }

    /// The page's last load again, where the title is, or for live, at the edge. A catch-up's archive is
    /// asked for again from where it is, as the same video going on.
    private func reopen(at place: Double? = nil) {
        if catchUpReadsStraight { return reopenArchive(at: shownSeconds) }
        guard let (message, position) = resumeLoad(at: place) else { return }
        AppLog.info("player", "loading it again at \(Int(position))s")
        goOn(message)
    }

    /// The same video going on, from the message's start: the page keeps its picks and added subtitles, which
    /// it would choose again from the settings for a video it loads. A live channel is loaded as new.
    private func goOn(_ message: [String: Any]) {
        let seconds = (JSON.number(message["startMs"]) ?? 0) / 1000
        reopenedFrom = seconds
        guard JSON.flag(message["live"]) != true, pageHeardLoaded else { return load(message) }
        shownSeconds = seconds
        load(message, reopen: true)
    }

    /// The page's last load, from where the title is: by the engine, or `place` where it has let the title go.
    private func resumeLoad(at place: Double?) -> (message: [String: Any], position: Double)? {
        guard var message = lastLoad else { return nil }
        // One that hadn't loaded yet has no place of its own: where it was to start.
        let from = loadedThisLoad ? place ?? 0 : (JSON.number(message["startMs"]) ?? 0) / 1000 - archiveOffset
        let position = (engine.currentTime > 0 ? engine.currentTime : from) + archiveOffset
        message["startMs"] = JSON.flag(message["live"]) == true ? 0 : JSON.finite(max(position, 0) * 1000)
        return (message, position)
    }

    // MARK: - Torrent and usenet streams (`EngineHost`)

    /// What to load once the stream it plays is open again; `goesOn` for the title that was playing, rather
    /// than one the page loads.
    private var awaiting: (message: [String: Any], goesOn: Bool)?
    /// When a stream open again was last loaded.
    private var streamLoaded: Date?

    /// Playing on with the app off the screen: in the background, in the Picture in Picture window or on an
    /// AirPlay receiver.
    private var playsAway: Bool {
        guard hasMedia, playsInBackground || inPictureInPicture() || onReceiver() else { return false }
        switch engine.state {
        case .playing: return true
        case .loading, .seeking: return !wantsPaused
        default: return false
        }
    }

    /// Off the screen, whether the stream engine is needed goes by what plays.
    func followAway() { EngineHost.shared.followAway() }

    /// Whether the title's stream has stopped and is being opened again: it's then loaded where it was as it
    /// comes back, and until then its errors mean nothing.
    private func waitsForStream(at place: Double? = nil) -> Bool {
        guard hasMedia, let page = pageURL, EngineHost.shared.isMoving(page) else { return false }
        if awaiting == nil, let message = resumeLoad(at: place ?? away?.at ?? shownSeconds)?.message {
            awaiting = (message, true)
        }
        guard awaiting != nil else { return false }
        state(["idle": false, "buffering": true])
        return true
    }

    /// A stream is open again, or can't be, and then the load of its old address says so.
    private func streamMoved(_ address: String) {
        if let (message, goesOn) = awaiting, message["url"] as? String == address {
            awaiting = nil
            streamLoaded = Date()
            return goesOn ? goOn(message) : load(message)
        }
        guard hasMedia, pageURL == address else { return }
        // Back but not in front yet, `cameBack` loads it.
        guard away == nil || engine.state == .playing else { return }
        streamLoaded = Date()
        reopen(at: away?.at ?? shownSeconds)
    }

    private func state(_ fields: [String: Any]) {
        var message = fields
        message["type"] = "player-state"
        send(message)
    }

    private func event(_ name: String) {
        send(["type": "player-event", "name": name])
    }

    /// The engine's seek, or for a catch-up archive read straight through, where the session can't
    /// reach: the archive asked for again from that minute, landing on the second once it holds it.
    private func seek(to seconds: Double, exact: Bool) {
        // A landing under way gives way to the page's seek.
        landing += 1
        archiveSeek = nil
        // Its stream is being opened again: it starts there instead.
        if awaiting != nil {
            awaiting?.message["startMs"] = JSON.finite(max(seconds, 0) * 1000)
            shownSeconds = seconds
            return state(["positionMs": JSON.finite(seconds * 1000)])
        }
        // Whether it's live is being asked: it starts there instead.
        if askingLive {
            askedStart = max(seconds, 0)
            lastLoad?["startMs"] = JSON.finite(max(seconds, 0) * 1000)
            shownSeconds = seconds
            return state(["positionMs": JSON.finite(seconds * 1000)])
        }
        guard archive != nil, lastLoad != nil, !engine.isLive, readsStraight else {
            if archive != nil, !loadedThisLoad { askedStart = max(seconds, 0) }
            Task { await engine.seek(to: seconds, exact: exact) }
            return
        }
        // A catch-up's retries count from where the page now asks for.
        catchUpRecovery = nil
        let local = seconds - archiveOffset
        // What the session holds up to where it has read lands from its cache. Not while a retry waits or a
        // reopened load still opens, which would land where it was asked for over this seek.
        if recoveryWait == nil, loadedThisLoad, !ended,
           local >= 0, let held = engine.residentRanges.last, held.contains(local) {
            archiveSeek = seconds
            shownSeconds = seconds
            Task { [weak self] in
                await self?.engine.seek(to: local, exact: exact)
                // Held to land, the page's seek took the landing's place.
                self?.endLandingHold()
            }
            return
        }
        reopenArchive(at: seconds)
    }

    /**
     * The archive asked for again from the minute `seconds` into the programme fall in, as the same video
     * going on (`reopenedLoad`): the page keeps its picks and added subtitles, and the load lands on
     * `seconds` once its read holds them (`land(within:)`).
     */
    private func reopenArchive(at seconds: Double) {
        guard let archive, var message = lastLoad else { return }
        recoveryWait?.cancel()
        recoveryWait = nil
        retryOnReturn = nil
        let offset = archive.offset(for: seconds)
        message["url"] = archive.address(fromSeconds: offset)
        message["archiveOffsetS"] = offset
        message["sequential"] = true
        message["startMs"] = 0
        let within = seconds - offset
        landWithin = within > 1 ? within : nil
        shownSeconds = seconds
        AppLog.info("player", "catch-up: its archive asked for again from \(Int(offset))s, for \(Int(seconds))s")
        load(message, reopen: true)
    }

    /// The engine's word on a seek: one a catch-up's read doesn't hold asks its archive for that minute.
    private func archiveSeekEvent(_ event: SeekEvent) {
        guard let wanted = archiveSeek else { return }
        switch event.outcome {
        case .rejected(.sourceNotSeekable):
            archiveSeek = nil
            guard archive != nil, loadedURL != nil, !ended else { return }
            AppLog.info("player", "catch-up: \(Int(wanted))s isn't in what the read holds")
            reopenArchive(at: wanted)
        case .began:
            break
        default:
            archiveSeek = nil
        }
    }

    /**
     * A load from the minute a place falls in: on to the second asked for once the read holds it, which a
     * straight read reaches at the link's speed. Given up after `landWait`, or `landWaitLongest` for a read
     * that keeps growing. Held paused to land, a read that stops growing for `heldLandStall` plays meanwhile,
     * in case the paused video stopped its read-ahead; it lands when the read gets there. As on the Apple TV.
     */
    private func land(within seconds: Double) {
        landing += 1
        let generation = self.generation, token = landing
        Task { [weak self] in
            let began = ProcessInfo.processInfo.systemUptime
            var until = began + Self.landWait
            var grew: (at: TimeInterval, buffered: Double)?
            while ProcessInfo.processInfo.systemUptime < until {
                guard let self, generation == self.generation, token == self.landing, !self.ended else { return }
                let buffered = self.engine.clock.bufferedPosition
                if buffered >= seconds + 1 { break }
                let now = ProcessInfo.processInfo.systemUptime
                if buffered > (grew?.buffered ?? 0) {
                    grew = (now, buffered)
                    // The archive answered with media, even with the video held.
                    self.mediaSinceReopen = true
                    self.noteReached()
                    until = min(max(until, now + Self.heldLandStall), began + Self.landWaitLongest)
                } else if self.landingHold, let grew, now - grew.at >= Self.heldLandStall {
                    AppLog.info("player", "catch-up: the read stopped at \(Int(buffered))s of \(Int(seconds))s while held to land; playing meanwhile")
                    self.endLandingHold()
                    until = now + Self.landWait
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard let self, generation == self.generation, token == self.landing, !self.ended else { return }
            await self.engine.seek(to: seconds)
            guard generation == self.generation, token == self.landing else { return }
            self.endLandingHold()
        }
    }

    private static let landWait: TimeInterval = 15
    /// The longest a landing waits on a read that keeps growing.
    private static let landWaitLongest: TimeInterval = 60
    /// How long a held landing waits on a read that has stopped growing before it plays meanwhile.
    private static let heldLandStall: TimeInterval = 3

    /// A load has landed, or given up on it: it plays, unless the page paused it meanwhile.
    private func endLandingHold() {
        guard landingHold else { return }
        landingHold = false
        guard loadedURL != nil, !ended else { return }
        if wantsPaused { engine.pause() } else { engine.play() }
        state(["buffering": engine.isBuffering, "paused": wantsPaused,
               "positionMs": JSON.finite((engine.currentTime + archiveOffset) * 1000)])
    }

    /// Brings `attemptReached` up to what the engine's clock says now, once this load has loaded (before,
    /// the clock may still be the last load's).
    private func noteReached() {
        guard loadedURL != nil, loadedThisLoad, archive != nil else { return }
        let reached = archiveOffset + max(engine.clock.currentTime, engine.clock.bufferedPosition)
        if reached.isFinite { attemptReached = max(attemptReached, reached) }
    }

    /**
     * A catch-up from an archive whose read ended short of the programme's length: the panel held the
     * programme only up to when it was asked for, as it was still on air, and it has recorded more since.
     * It's asked for again from the start of the minute it got to, as a seek past what was read is, and
     * the page, which isn't told it ended, plays on, as far behind the channel as before. Up to a minute
     * is seen again; panels send an archive at about real time, so landing on the second stood still.
     * Only after a read of `archiveReadOnSeconds` or more: about as much more has been recorded in that
     * time, so a short one means it has nearly caught the channel up, and it ends as before, where the
     * page goes on to the live channel. Within `archiveEndSeconds` of the programme's length, it ended
     * where the programme did, and ends too. Needs no clock: the address's start is in the panel's own
     * time zone. As on the Apple TV. Returns whether it read on.
     */
    private func readOnInArchive() -> Bool {
        guard let archive, lastLoad != nil, !ended, !engine.isLive, let began = readBegan else { return false }
        let reached = engine.currentTime + archiveOffset
        let readFor = ProcessInfo.processInfo.systemUptime - began
        guard reached > 0, reached < archive.length - Self.archiveEndSeconds, readFor >= Self.archiveReadOnSeconds
        else { return false }
        // The minute's start, which the archive's address starts at, so there's nothing to land on.
        let offset = archive.offset(for: reached)
        AppLog.info("player", "catch-up: its archive ended at \(Int(reached))s of \(Int(archive.length))s after "
            + "\(Int(readFor))s, still being recorded; asked for again")
        reopenArchive(at: offset)
        return true
    }
    /// When this load asked for its video: a catch-up's archive held what had been recorded by then.
    private var readBegan: TimeInterval?
    /// A read shorter than this ends at the channel's edge, near enough to go on to it live.
    private static let archiveReadOnSeconds: TimeInterval = 120
    /// An end this near the programme's length is the programme's own.
    private static let archiveEndSeconds: Double = 90

    /// Once per title: a source the engine found fabricating byte ranges, loaded again to read
    /// straight through. Mid-video, as on the Apple TV, it's the same video going on (`reopenedLoad`), its
    /// picks and added subtitles kept, and a catch-up's archive picks up where it was, or where the page
    /// asked it to start, from that minute. True when it did.
    private func loadSequentially() -> Bool {
        guard engine.errorInfo?.kind == .sourceFabricatesRanges, !ended, var message = lastLoad,
              JSON.flag(message["sequential"]) != true, JSON.flag(message["live"]) != true else { return false }
        AppLog.warn("player", "origin fabricates ranges; loading again as sequential")
        message["sequential"] = true
        lastLoad = message
        let resume = max(shownSeconds, (JSON.number(message["startMs"]) ?? 0) / 1000)
        if archive != nil, resume > 1 {
            reopenArchive(at: resume)
        } else {
            load(message, reopen: pageHeardLoaded)
        }
        return true
    }

    /// An HLS stream taken for a finished video, which AVPlayer then gave up on, as it does on a live one it's told
    /// is finished: once more as live, before the page hears of it. One that knows its length failed for its own
    /// reasons. As on the Apple TV. True when it did.
    private func loadAsLive(_ error: String) -> Bool {
        guard !ended, archive == nil, !engine.isLive, engine.videoRoute == .remoteBypass, !(engine.duration > 0),
              var message = lastLoad, JSON.flag(message["live"]) != true, JSON.flag(message["trailer"]) != true
        else { return false }
        AppLog.warn("player", "AVPlayer gave up on the HLS as a finished video (\(error)); loading again as live")
        message["live"] = true
        message["startMs"] = 0
        load(message)
        return true
    }

    /**
     * A live channel whose audio the engine's own reader identified none of, every track at 0 channels, plays
     * silent there: once more on AVPlayer, which reads the playlist itself, before the page hears it loaded. A
     * picture AVPlayer can't show goes back to the engine's reader by its own fallback. As on the Apple TV.
     */
    private var loadsOnAVPlayer: Bool {
        let audio = engine.audioTracks
        return engine.isLive && !liveOnAVPlayer && engine.videoRoute != .remoteBypass
            && !audio.isEmpty && audio.allSatisfy { $0.channels <= 0 }
    }

    /**
     * A live channel can start frozen on its first picture and play, with sound, after a pause and play. The app
     * does that itself, once, a few seconds after the load, unless the page has paused it: on AVPlayer always, as
     * its clock may move while the picture holds; on the engine's own reader when the clock hasn't moved. As on
     * the Apple TV.
     */
    private func nudgeFrozenLiveStart() {
        let generation = self.generation
        let began = engine.clock.currentTime
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, generation == self.generation, self.hasMedia, !self.wantsPaused, !self.engine.isSeeking,
                  UIApplication.shared.applicationState == .active || self.playsAway else { return }
            let moved = self.engine.clock.currentTime - began
            guard self.liveOnAVPlayer || moved < 0.5 else { return }
            AppLog.info("player", String(format: "the live channel moved %.1f s in 3 s; pausing and playing it once", moved))
            self.nudging = true
            self.engine.pause()
            try? await Task.sleep(nanoseconds: 500_000_000)
            if generation == self.generation, self.hasMedia {
                // Paused from the page meanwhile, it stays paused, which the page hears now.
                if self.wantsPaused { self.state(["paused": true]) } else { self.engine.play() }
            }
            // The play's own state change arrives after this call.
            DispatchQueue.main.async { MainActor.assumeIsolated { self.nudging = false } }
        }
    }

    /// The bytes each of the page's skips lands on, fetched while the link has room, so a skip doesn't wait on a
    /// request. Sent for each video, and held until it's loaded.
    private func applySkipLandings() {
        guard loadedURL != nil, loadedThisLoad, !ended, !engine.isLive, archive == nil else { return }
        engine.prefetchLandings(atSeconds: skipEnds)
    }

    /// The next episode's first bytes, and its index at the end where the file keeps it, fetched as the countdown
    /// to it comes up, so it opens without waiting for them; none named drops the fetch. The engine takes them only
    /// for this very address and headers. As on the Apple TV.
    private func warmNext(_ message: [String: Any]) {
        warming?.cancel()
        warming = nil
        guard let text = message["url"] as? String, let url = Self.playable(text), !url.isFileURL,
              !EngineHost.shared.serves(text) else { return }
        let headers = Self.headers(message)
        warming = Task.detached(priority: .utility) {
            let report = await AetherEngine.prewarm(url: url, httpHeaders: headers)
            guard !Task.isCancelled else { return }
            AppLog.info("player", "warmed the next video: \(report)")
        }
    }

    private static func headers(_ message: [String: Any]) -> [String: String] {
        (message["headers"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
    }

    /*
     * A catch-up from an archive whose stream broke off once it played: asked for again from where it was,
     * as the same video going on (`reopenedLoad`). What happens to the retry tells the kinds of break apart:
     * - the panel has nothing for that minute (404, 410): on from the minute after;
     * - the panel answered with another error status (a 500 or 502 for a file it lacks): the same place once
     *   more after a wait, then the minute after;
     * - no answer at all (a timeout, a reset, no network): the same place after a wait, 1 s, then 2, 4, 8 and
     *   16, then the failure goes to the page;
     * - a refusal (401, 403, 429): the panel's connection limit, most likely, so the same place after the same
     *   waits, three times, never a skip;
     * - broken again where it had: once more at the same place, as a retry's read refills to about the last
     *   break either way; a second time, the archive is damaged there and the minute after it is next.
     * Past the programme's end it ends as played through, and the page goes on to the channel if it's still
     * on air. A certificate rejection or a full disk still goes to the page. Ported from the Apple TV app.
     * Returns whether it took the failure on.
     */
    private func recoverCatchUp(_ error: String) -> Bool {
        guard let archive, catchUpPlayed, loadedURL != nil, !ended, !engine.isLive, readsStraight,
              JSON.flag(lastLoad?["live"]) != true else { return false }
        let info = engine.errorInfo
        if let kind = info?.kind, kind == .sourceCertificateRejected || kind == .storageExhausted { return false }
        let status = info.flatMap { info -> Int? in
            guard info.kind == .sourceRefused || info.kind == .sourceOpenFailed || info.kind == .sourceRateLimited,
                  let code = info.underlyingCode, (400..<600).contains(code) else { return nil }
            return code
        }
        let gap = status == 404 || status == 410
        // The panel refusing a programme that played: its login worked, so this is most likely its connection
        // limit still counting the connection that broke. The same place after a wait, a few times, never a skip.
        let refused = info?.kind == .sourceRateLimited || status == 401 || status == 403 || status == 429
        let failure: CatchUpFailure = refused ? .refused : status != nil ? .status : .noAnswer
        // Where this load's read got, before anything below starts another: a retry that broke short of the
        // last break is the network again, not the archive there.
        noteReached()
        let reached = attemptReached
        // The read runs ahead of the playhead, and the engine reports the break as the read fails: the break
        // is where the read got, the place to go on from is the playhead.
        let breakAt = max(reached, shownSeconds)
        let next: CatchUpRecovery
        let why: String
        if let last = catchUpRecovery, breakAt < last.breakAt + Self.catchUpProgressSeconds {
            // An open that loaded is the archive answering too: its probe read the minute's media.
            let answered = mediaSinceReopen || loadedThisLoad
            let againThere = !refused && answered && reached >= last.breakAt - 1
            // Broken again where it had, a second time: a retry refills its read to about the last break
            // whether or not the archive is damaged there, so once is the network as likely as the archive.
            let damaged = againThere && last.failure == failure && last.repeats >= 1
            if damaged || (!refused && (gap
                || (status != nil && last.failure == .status && last.tries >= Self.catchUpStatusTries))) {
                let past = Double(Int(last.breakAt / 60) + 1) * 60
                next = CatchUpRecovery(seconds: past, breakAt: past, skips: last.skips + 1, tries: 1)
                why = damaged ? "it broke again where it had, a second time"
                    : gap ? "the archive has nothing there" : "the panel answered \(status ?? 0) there"
            } else {
                next = CatchUpRecovery(seconds: max(last.seconds, shownSeconds), breakAt: last.breakAt,
                                       skips: last.skips,
                                       tries: last.failure == failure ? last.tries + 1 : 1,
                                       repeats: againThere && last.failure == failure ? last.repeats + 1 : 0,
                                       failure: failure)
                why = refused ? "the panel refused it (\(status.map(String.init) ?? "metered"))"
                    : againThere ? "it broke again where it had"
                    : status.map { "the panel answered \($0)" }
                    ?? (answered ? "it broke at \(Int(reached))s, short of where it had" : "no answer from the archive")
            }
        } else if gap {
            // A seek or a skip into a stretch the panel has nothing for: on from the minute after, at once.
            let past = Double(Int(breakAt / 60) + 1) * 60
            next = CatchUpRecovery(seconds: past, breakAt: past, skips: 1, tries: 1)
            why = "the archive has nothing there"
        } else {
            next = CatchUpRecovery(seconds: shownSeconds, breakAt: breakAt, skips: 0, tries: 1, failure: failure)
            why = refused ? "the panel refused it (\(status.map(String.init) ?? "metered"))" : "the stream broke off"
        }
        let skipped = next.skips > (catchUpRecovery?.skips ?? 0)
        if Int(next.seconds / 60) >= Int((archive.length / 60).rounded(.up)) {
            AppLog.info("player", "catch-up: \(why) (\(error)) with no minute of the archive left: ended")
            noteBreak("\(why); no minute of the archive left, ended", skipped: false)
            catchUpRecovery = nil
            landingHold = false
            restoringPicks = false
            end("eof", error: nil)
            return true
        }
        let limit = refused ? Self.catchUpRefusedTries : Self.catchUpTries
        guard next.skips <= Self.catchUpSkips, next.tries <= limit else {
            AppLog.warn("player", "catch-up: gave up at \(Int(shownSeconds))s (\(why), \(error)), "
                + "\(limit) tries at one place or \(Self.catchUpSkips) minutes skipped")
            noteBreak("\(why); gave up", skipped: false)
            catchUpRecovery = nil
            landingHold = false
            restoringPicks = false
            return false
        }
        catchUpRecovery = next
        let wait = Self.catchUpBackoff(next.tries)
        AppLog.info("player", "catch-up: \(why) at \(Int(shownSeconds))s, read to \(Int(reached))s (\(error)): its archive again from "
            + "\(Int(next.seconds))s in \(Int(wait))s, try \(next.tries), \(next.skips) minutes skipped")
        noteBreak("\(why); again from \(Int(next.seconds))s after \(Int(wait))s, try \(next.tries)", skipped: skipped)
        let generation = self.generation
        recoveryWait = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled, generation == self.generation, self.recoveryWait != nil else { return }
            self.recoveryWait = nil
            // Not in the background, where the load would open a connection iOS may suspend.
            if UIApplication.shared.applicationState == .background {
                AppLog.info("player", "catch-up: the retry waits for the app to come back")
                self.retryOnReturn = next.seconds
                return
            }
            self.reopenArchive(at: next.seconds)
        }
        // The page goes on seeing buffering through the wait, where it was.
        state(["buffering": true])
        return true
    }

    /// A catch-up's break, for the diagnostics.
    private func noteBreak(_ what: String, skipped: Bool) {
        catchUpBreaks += 1
        if skipped { catchUpSkippedMinutes += 1 }
        let time = Date().formatted(date: .omitted, time: .standard)
        catchUpBreakLog.append("\(time) at \(Int(shownSeconds))s: \(what)")
        if catchUpBreakLog.count > 5 { catchUpBreakLog.removeFirst(catchUpBreakLog.count - 5) }
    }

    private func end(_ reason: String, error: String?) {
        guard !ended, loadedURL != nil else { return }
        keepLastVideo(reason == "error" ? "failed: \(error ?? "?")" : "played to the end")
        // Its last position first, as the page takes the end to be after it.
        flushPosition()
        ended = true
        var message: [String: Any] = ["type": "player-ended", "reason": reason, "error": JSON.orNull(error)]
        if reason == "error" {
            // The link's own answer, as it was opened (a 404, a 500) or refused mid-video.
            let info = engine.errorInfo
            var status = lastStatus
            if let info, info.kind == .sourceRefused || info.kind == .sourceRateLimited || info.kind == .sourceOpenFailed,
               let code = info.underlyingCode, (400..<600).contains(code) { status = code }
            if let status { message["status"] = status }
            if let info { message["cause"] = info.message }
            AppLog.warn("player", "ended with an error: \(error ?? "?") status=\(status.map(String.init) ?? "-")")
        } else {
            AppLog.info("player", "ended reason=\(reason)")
        }
        send(message)
    }

    /// The video's report as it goes, for the diagnostics of a problem met once it has closed.
    private func keepLastVideo(_ ending: String) {
        // Not one that never opened, which would take the place of a report worth having; one that failed to counts.
        guard loadedURL != nil, !ended, loadedThisLoad || ending.hasPrefix("failed") else { return }
        let at = Int(shownSeconds)
        lastVideo = ["Last video: \(loadedTitle ?? title ?? "?"), \(ending)"
            + (at > 0 ? String(format: " at %d:%02d:%02d", at / 3600, at / 60 % 60, at % 60) : "")
            + ", \(Date().formatted(date: .omitted, time: .standard))"]
            + PlayerReport.lines(engine, health: health, upscales: playingUpscaled == true)
            + (catchUpDiagnostics.isEmpty ? [] : [catchUpDiagnostics])
    }

    private func trackJSON(_ track: TrackInfo, type: String) -> [String: Any]? {
        guard track.id >= 0 else { return nil }
        // An added subtitle goes by the id the page knows it by, which a reopened load keeps (`addedSubtitles`).
        let added = type == "subtitle" ? addedSubtitles.first { $0.engineID == track.id } : nil
        var json: [String: Any] = [
            "id": String(added?.pageID ?? track.id),
            "type": type,
            "default": track.isDefault,
            "forced": track.isForced,
            "hearingImpaired": track.isHearingImpaired,
            "visualImpaired": track.isVisualImpaired,
            "external": track.isExternal,
        ]
        // An added file's title as the page named it: the page finds the file's text by it.
        var title = track.isExternal ? track.name : track.name.trimmingCharacters(in: .whitespaces)
        // The page tells commentary from the title alone, so a file's commentary flag says so there: it took the
        // track for the main one, and could pick it by default.
        if track.isCommentary, !title.localizedCaseInsensitiveContains("commentary") {
            title = title.isEmpty ? "Commentary" : "\(title) · Commentary"
        }
        if type == "audio" {
            // So the track list says which one has Atmos, as the file's own names often don't.
            let profile = track.profile ?? ""
            if track.isAtmos || profile.localizedCaseInsensitiveContains("atmos") {
                if !title.localizedCaseInsensitiveContains("atmos") {
                    title = title.isEmpty ? "Dolby Atmos" : "\(title) · Dolby Atmos"
                }
            } else if track.isDTSX || profile.localizedCaseInsensitiveContains("DTS:X"),
                      !title.localizedCaseInsensitiveContains("DTS:X") {
                title = title.isEmpty ? "DTS:X" : "\(title) · DTS:X"
            }
        }
        if !title.isEmpty { json["title"] = title }
        // No language rather than ISO 639's codes for none: the page takes two "und" tracks for the same language.
        if !SubtitleChoice.hasNoLanguage(track) { json["language"] = track.language }
        if !track.codec.isEmpty { json["codec"] = Self.pageCodec(track.codec) }
        if let url = added?.url { json["url"] = url }
        return json
    }

    /**
     * A codec as the page names it, by FFmpeg's codec descriptors, as the desktop and Android apps report them. The
     * engine's is libavcodec's decoder name: the page took a PGS track (`pgssub`) or an SRT one (`srt`) for none it
     * could match an added one against, and its automatic subtitle sync never started. As on the Apple TV.
     */
    private static func pageCodec(_ codec: String) -> String {
        switch codec.lowercased() {
        case "srt": return "subrip"
        case "pgssub": return "hdmv_pgs_subtitle"
        case "dvdsub": return "dvd_subtitle"
        case "dvbsub": return "dvb_subtitle"
        case "libzvbi_teletextdec": return "dvb_teletext"
        case "dca": return "dts"
        case "mp3float": return "mp3"
        case "mp2float": return "mp2"
        case "mp1float": return "mp1"
        case "libdav1d": return "av1"
        default: return codec
        }
    }

    /**
     * The subtitle a video starts with (`SubtitleChoice`). Where `default` finds none on a stream AVPlayer reads
     * itself, one it picked by the system's caption settings stays. As on the Apple TV.
     */
    private func pickSubtitle() {
        guard let message = lastLoad else { return }
        lastPickedOver = (engine.subtitleTracks.count, engine.activeSubtitleTrackIndex)
        let mode = (message["subtitleMode"] as? String).flatMap(SubtitleMode.init(rawValue:)) ?? .default
        let pick = SubtitleChoice.pick(
            from: engine.subtitleTracks, audio: engine.audioTracks.first { $0.id == engine.activeAudioTrackIndex },
            mode: mode, languages: JSON.strings(message["subtitleLanguages"]), types: JSON.strings(message["subtitleTypes"]))
        ownSubtitle = pick?.id
        if let pick {
            guard engine.activeSubtitleTrackIndex != pick.id else { return }
            AppLog.info("subtitles", "picked track \(pick.id) (\(pick.codec), \(pick.language ?? "no language"))")
            engine.selectSubtitleTrack(index: pick.id)
        } else if engine.activeSubtitleTrackIndex != nil {
            // AVPlayer's own pick, by the system's caption settings: it stays in `default`, and for a trailer, whose
            // captions often name no language, which the mode goes by, unless subtitles are set to None.
            let stays = engine.videoRoute == .remoteBypass
                && (mode == .default || mode != .none && JSON.flag(message["trailer"]) == true)
            if !stays { engine.clearSubtitle() }
        }
    }

    /// A stream AVPlayer reads itself lists its subtitles only once its playlist is read, often after the load, and
    /// AVPlayer may pick one by the system's caption settings: the app picks again then, unless the page has.
    private func repickLateSubtitle() {
        guard loadedURL != nil, loadedThisLoad, !ended, !restoringPicks, engine.videoRoute == .remoteBypass,
              pageSubtitle == nil else { return }
        if let last = lastPickedOver, last.tracks == engine.subtitleTracks.count,
           last.active == engine.activeSubtitleTrackIndex { return }
        pickSubtitle()
    }

    private func sendTracks() {
        let tracks = engine.audioTracks.compactMap { trackJSON($0, type: "audio") }
            + engine.subtitleTracks.compactMap { trackJSON($0, type: "subtitle") }
        send(["type": "player-tracks", "tracks": tracks])
    }

    private func sendChapters(_ list: [ChapterInfo]? = nil) {
        let chapters: [[String: Any]] = (list ?? engine.mediaChapters).map { chapter in
            var json: [String: Any] = ["startMs": JSON.finite(chapter.startSeconds * 1000)]
            if !chapter.name.isEmpty { json["title"] = chapter.name }
            return json
        }
        send(["type": "player-chapters", "chapters": chapters])
    }

    private func sendAll() {
        var full: [String: Any] = [
            "idle": loadedURL == nil,
            "paused": loadedURL == nil ? wantsPaused : engine.state != .playing,
            "buffering": engine.isBuffering,
            "seeking": engine.isSeeking,
            "volume": volume,
            "maxVolume": 1.0,
            "muted": muted,
            "speed": shownSpeed,
            "audio": JSON.id(engine.activeAudioTrackIndex),
            "subtitle": JSON.id(engine.activeSubtitleTrackIndex.map { pageSubtitleID($0) }),
        ]
        if holding { full["buffering"] = true }
        if loadedURL != nil {
            full["positionMs"] = JSON.finite((holding || askingLive ? shownSeconds : engine.currentTime + archiveOffset) * 1000)
            if engine.duration > 0 { full["durationMs"] = JSON.finite(shownDuration(engine.duration) * 1000) }
            if let range = lastLiveRange {
                full["liveRange"] = ["startMs": Double(range.start) * 1000, "endMs": Double(range.end) * 1000]
            }
        }
        state(full)
        // A reopened load's tracks go once its picks are back (`restorePicks`).
        if !restoringPicks { sendTracks() }
        sendChapters()
    }

    private func reject(_ reason: String) {
        AppLog.warn("player", "refused: \(reason)")
        send(["type": "error", "message": reason])
    }

    // MARK: - From the page

    /// False for a message that isn't the player's.
    func handle(_ type: String, _ message: [String: Any]) -> Bool {
        switch type {
        case "player-load":
            reopenedFrom = nil
            load(resumed(message))
        case "player-stop": stop()
        case "player-set": change(message)
        case "player-seek":
            guard let ms = JSON.number(message["positionMs"]) else { break }
            // On a keyframe up to `snapMs` away is as good: the engine's can be 10 s away, a skip's end with it.
            let exact = (JSON.number(message["snapMs"]) ?? 0) < 10_000
            seek(to: max(ms, 0) / 1000, exact: exact)
        // Go live inside a live channel's rewind window, without opening it again.
        case "player-live-edge":
            guard loadedURL != nil, !ended, engine.isLive else { break }
            Task { await engine.seekToLiveEdge() }
        case "player-subtitle-add": addSubtitle(message)
        case "subtitle-file": addSubtitleFile(message)
        // Whether the page can draw ASS subtitles itself (web/ios-host.patch).
        case "player-ass-ready": overlay.page.setReady(JSON.flag(message["ready"]) == true)
        case "player-style": style(message)
        case "player-sync": sendAll()
        case "player-thumbnail": thumbnail(message)
        case "player-subtitle-index":
            // Every line of the file's own subtitles, which the page's subtitle sync matches against.
            Task { [weak self] in
                guard let self else { return }
                let current = self.generation
                let tracks = await self.subtitleTimelines()
                guard current == self.generation else { return }
                var answer: [String: Any] = [:]
                for (id, lines) in tracks ?? [:] { answer[String(id)] = lines.map { ["startMs": $0.start, "endMs": $0.end] } }
                self.send(["type": "player-subtitle-index", "tracks": tracks == nil ? NSNull() : answer])
            }
        case "player-subtitle-lines":
            guard let track = message["track"] as? String, let index = Int(track), hasMedia else {
                lines.stop()
                break
            }
            lines.start(index) { [weak self] found in
                self?.send(["type": "player-subtitle-lines", "track": track, "lines": found])
            }
        // The page writes the readout from these, as it does for the Android app's ExoPlayer.
        case "player-stats":
            send(PlayerReport.stats(engine, health: health, maxChannels: shaping.maxChannels, upscales: playingUpscaled == true))
        // The stretches the page offers to skip or skips itself.
        case "player-skips":
            skipEnds = (message["segments"] as? [[String: Any]] ?? []).compactMap { segment in
                guard let start = JSON.number(segment["startMs"]), let end = JSON.number(segment["endMs"]), end > start
                else { return nil }
                return end / 1000
            }
            applySkipLandings()
        // The episode that plays next, named as the countdown to it comes up (web/ios-host.patch).
        case "player-warm": warmNext(message)
        case "player-stats-overlay", "player-controls", "player-unqueue":
            break
        case "player-settings":
            if let delay = JSON.number(message["audioDelayMs"]) {
                audioDelay = delay / 1000
                if hasMedia { engine.setAudioDelay(audioDelay) }
            }
            setShaping(message)
            // Read at the next load, as on the Apple TV: none of them can change under a playing video.
            if let on = JSON.flag(message["dolbyVision"]) { dolbyVision = on }
            if let on = JSON.flag(message["dolbyVisionFel"]) { dolbyVisionFel = on }
            if let on = JSON.flag(message["objectAudio"]) { objectAudio = on }
            if let on = JSON.flag(message["hardwareDecoding"]) { hardwareDecoding = on }
            // Before the switch, which a playing video's rebuild reads the scaler from.
            if let on = JSON.flag(message["upscalingAnime"]) { upscalingAnime = on }
            if let on = JSON.flag(message["upscalingLive"]) { upscalingLive = on }
            if let on = JSON.flag(message["upscaling"]) { setUpscaling(on) }
            if let minutes = JSON.number(message["liveRewindMinutes"]) { liveRewindMinutes = max(minutes, 0) }
            if let cache = message["softwareCache"] as? String {
                softwarePacketCache = cache == "memory" ? .memory : cache == "disk" ? .disk : .automatic
            }
        case "now-playing":
            let item = message["item"] as? [String: Any]
            nowPlaying.setItem(item)
            // Settings > Player > Leaving the app, as the Android app reads them.
            if let item {
                title = [item["title"], item["subtitle"]].compactMap { $0 as? String }.joined(separator: " · ")
                if loadedThisLoad, loadedTitle == nil { loadedTitle = title }
                playsInBackground = JSON.flag(item["background"]) == true
                leavingChanged(JSON.flag(item["pip"]) != false)
            }
        default:
            return false
        }
        return true
    }

    /// The Sound settings as the engine shapes audio, which a playing title takes up where it is.
    private func setShaping(_ message: [String: Any]) {
        let channels = ["stereo": 2, "5.1": 6, "7.1": 8][message["audioChannels"] as? String ?? "auto"]
        askedShaping = AudioShaping(
            maxChannels: channels,
            dialogueGainDB: JSON.number(message["dialogueBoost"]) ?? 0,
            compressor: JSON.flag(message["nightMode"]) == true ? .night : nil,
            binaural: JSON.flag(message["binaural"]) == true
        )
        applyShaping()
    }

    /**
     * The page's shaping, with binaural kept to headphones that take it (`BinauralOutput`): not the
     * speaker, AirPlay, HDMI or a car, where a headphone mix would only be squeezed into stereo, and not
     * headphones with Spatial Audio on, which render surround themselves with Apple's head tracking. Run
     * again as the output changes, which a playing title takes up where it is.
     */
    private func applyShaping() {
        var next = askedShaping
        next.binaural = askedShaping.binaural && output.takesBinaural
        if !askedShaping.binaural {
            loggedOutput = nil
        } else if loggedOutput != output {
            loggedOutput = output
            AppLog.info("player", output.takesBinaural ? "binaural on: headphones" : "binaural off: \(output.reason)")
        }
        guard next != shaping else { return }
        shaping = next
        AppLog.info("player", "audio shaping \(next.summary)")
        if loadedURL != nil { engine.setAudioShaping(next) }
    }

    /// Reads the output again off the main thread (`BinauralOutput.read`), then shapes by it. One read at a
    /// time, as each can wait seconds on the audio server while a route renegotiates; asked again while one
    /// runs, one more follows it, so the last read always comes after the last change.
    private func readOutput() {
        guard !readingOutput else { outputStale = true; return }
        readingOutput = true
        BinauralOutput.read { [weak self] output in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.readingOutput = false
                if output != self.output {
                    self.output = output
                    self.applyShaping()
                }
                if self.outputStale {
                    self.outputStale = false
                    self.readOutput()
                }
            }
        }
    }

    private var readingOutput = false
    private var outputStale = false

    /// An http(s) address, or a finished download's file inside the app's downloads folder,
    /// which the page names by the path the queue reported.
    static func playable(_ text: String) -> URL? {
        if let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            return url
        }
        return DownloadQueue.shared.localFile(text)
    }

    /// A page that loads again never owns the video the last one started.
    /// - Parameter reopens: the page loads again on the player's own page, which opens the
    ///   title again by itself, from where it was first started. It starts where it was instead.
    func pageLoading(reopens: Bool = false) {
        resumeAt = nil
        // A catch-up read straight through is reopened by its archive, which this can't resume.
        if reopens, hasMedia, JSON.flag(lastLoad?["live"]) != true, !catchUpReadsStraight {
            // Coming back may have just loaded it again, which hasn't reached its place yet.
            let seconds = max(engine.currentTime, reopenedFrom ?? 0)
            if seconds >= 1 {
                resumeAt = (seconds * 1000, Date().addingTimeInterval(120))
                AppLog.info("player", "the page loads again; its title starts again at \(Int(seconds))s")
            }
        }
        if loadedURL != nil { stop() }
        awaiting = nil
        // The next page says so again.
        overlay.page.setReady(false)
        nowPlaying.setItem(nil)
    }

    /// Where the title the page reopens after loading again starts, for a while.
    private var resumeAt: (ms: Double, until: Date)?

    /// The page's first load after it loaded again, from where its title was stopped.
    private func resumed(_ message: [String: Any]) -> [String: Any] {
        guard let resume = resumeAt else { return message }
        resumeAt = nil
        guard Date() < resume.until, JSON.flag(message["live"]) != true, JSON.flag(message["append"]) != true,
              (JSON.number(message["startMs"]) ?? 0) < resume.ms else { return message }
        var message = message
        message["startMs"] = resume.ms
        return message
    }

    /// A trailer AVPlayer reads as it is: YouTube's HLS, or an address naming HLS or a container AVFoundation
    /// opens. One in Matroska, WebM or the like stays on the engine.
    private static func playsOnAVPlayer(_ url: URL) -> Bool {
        guard url.scheme?.lowercased().hasPrefix("http") == true else { return false }
        return YouTube.serves(url)
            || ["m3u8", "m3u", "mp4", "m4v", "mov"].contains(url.pathExtension.lowercased())
    }

    /// - Parameters:
    ///   - reopen: the same video going on from another place (`reopenedLoad`), a catch-up's archive
    ///     asked for again; otherwise a video the page loads.
    ///   - onAVPlayer: a live channel again on AVPlayer, its sound unidentified on the engine's reader (`loadsOnAVPlayer`).
    private func load(_ message: [String: Any], reopen: Bool = false, onAVPlayer: Bool = false) {
        awaiting = nil
        // A torrent's or usenet release's stream can have moved from the address the page has for it.
        guard let page = message["url"] as? String else { return reject("only http(s) urls and downloaded files play") }
        if EngineHost.shared.isMoving(page) {
            awaiting = (message, reopen)
            return state(["idle": false, "buffering": true])
        }
        var text = EngineHost.shared.current(page)
        guard var url = Self.playable(text)
        else { return reject("only http(s) urls and downloaded files play") }
        let headers = Self.headers(message)
        let startMs = JSON.number(message["startMs"]) ?? 0

        var options = LoadOptions()
        options.httpHeaders = headers
        options.isLive = JSON.flag(message["live"]) ?? false
        // An origin that answers byte ranges with other bytes, as IPTV catch-up archives do, is
        // read straight through from its start, its length taken from the server (AE#958).
        let sequential = JSON.flag(message["sequential"]) == true && !options.isLive
        let length = JSON.number(message["durationMs"]).flatMap { $0 > 0 ? $0 / 1000 : nil }
        if let shifted = JSON.number(message["archiveOffsetS"]), archive != nil {
            // A reopen of the same archive from a later minute.
            archiveOffset = shifted
        } else {
            // Known by its address alone, as on the Apple TV: what's done for it as a catch-up waits for it to be
            // read straight through (`readsStraight`), which the page, a reload or the engine itself can decide.
            archive = options.isLive ? nil : Timeshift(text, length: length)
            archiveOffset = 0
            if sequential || archive != nil {
                AppLog.info("player", "catch-up address \(Timeshift.describe(text)): \(archive == nil ? "not seekable" : "seekable by minute")")
            }
            // Read straight through, a place to start from is reached by asking for the archive from that minute.
            if let archive, sequential, startMs > 0 {
                archiveOffset = archive.offset(for: startMs / 1000)
                if archiveOffset > 0, let shifted = Self.playable(archive.address(fromSeconds: archiveOffset)) {
                    text = archive.address(fromSeconds: archiveOffset)
                    url = shifted
                } else {
                    archiveOffset = 0
                }
            }
        }
        // Ten minutes ahead on disk for a video, read by the native route's segment cache and the software player's
        // packet cache alike. Not in Low Data Mode, nor on mobile data or a hotspot with the page's Mobile data saver on,
        // where a video left early has all of it paid for: those keep the engine's own 40 s, about the least that plays
        // through. Nor for a downloaded file, which is here already, or live, which can't be read ahead of the broadcast.
        // The engine sizes it as a video loads, so one started on Wi-Fi keeps its ten minutes as the phone leaves it.
        if !options.isLive, !url.isFileURL {
            if !DownloadQueue.shared.sparesData {
                options.forwardBufferSegments = Self.windowSegments
                options.sessionCacheByteBudget = Self.windowBytes
            }
        }
        if sequential {
            options.sequentialOrigin = true
            // A catch-up read straight through keeps a minute ahead: the engine reports a break as the read fails,
            // up to what it holds ahead of the playhead, and each time the archive is asked for again it reads
            // its minute from the start, so a short read-ahead keeps both the re-read and a skip past a damaged
            // stretch small. An IPTV archive is a few Mbit/s, so a minute still rides out an ordinary hiccup.
            // As on the Apple TV.
            if archive != nil { options.forwardBufferSegments = Self.catchUpWindowSegments }
            // What this address sends: a catch-up's minutes from where it starts, else the page's length.
            options.declaredDurationSeconds = (archive?.length ?? length).map { max($0 - archiveOffset, 1) }
        }
        if !options.isLive, !url.isFileURL {
            let seconds = options.forwardBufferSegments.map { $0 * 4 }
            AppLog.info("player", "reads \(seconds.map { "\($0) s" } ?? "the engine's own 40 s") ahead, "
                + (DownloadQueue.shared.sparesData ? "sparing data" : "not sparing data"))
        }
        let trailer = JSON.flag(message["trailer"]) == true
        let fromEngine = EngineHost.shared.serves(page)
        // Reopened too: the engine numbers the added subtitles afresh.
        receiverSubtitles.reset()
        if !reopen {
            // A video the page loads: what the last one kept goes.
            keepLastVideo("another video took its place")
            loadedTitle = nil
            skipEnds = []
            health = PlaybackHealth()
            pageURL = message["url"] as? String
            addedSubtitles = []
            nextAddedPageID = AetherEngine.externalSubtitleTrackIDBase
            pageAudio = nil
            pageAudioLanguage = nil
            pageSubtitle = nil
            pageHeardLoaded = false
            catchUpRecovery = nil
            catchUpPlayed = false
            catchUpBreaks = 0
            catchUpSkippedMinutes = 0
            catchUpBreakLog = []
            pageLength = length
            foundStraight = false
            shownSeconds = startMs / 1000
            // A catch-up started partway lands on its place too, its archive asked for from that minute.
            let within = startMs / 1000 - archiveOffset
            landWithin = archive != nil && sequential && within > 1 ? within : nil
        }
        options.preferredAudioLanguages = JSON.strings(message["audioLanguages"])
        options.audioShaping = shaping
        // ASS and SSA events keep their markup, for libass to draw them as styled.
        options.preserveASSMarkup = true
        // An MKV's fonts are read after its first frame, and by default only once 15 s are buffered, up to 10 s in
        // on a slow link: until then ASS signs are drawn in a stand-in font. Read right after the first frame.
        options.readsContainerAttachmentsAtFirstFrame = true
        // TrueHD Atmos and DTS:X with their heights, which iOS plays as Spatial Audio (OS 26 and later), with
        // the page's TrueHD Atmos and DTS:X heights switch on and Channels on Automatic: a channel cap shapes the
        // sound, which the engine would put ahead of the render anyway.
        if objectAudio && shaping.maxChannels == nil { options.objectAudioRendering = .render(.l714) }
        // The page's Dolby Vision switch: off plays Dolby Vision as its HDR10 / HLG base layer. Profile 5 has
        // no base layer and keeps Dolby Vision either way.
        if !dolbyVision { options.dolbyVisionHandling = .baseLayerOnly }
        // The page's Dolby Vision profile 7 FEL switch: the engine folds a full enhancement layer into the
        // 8.1 RPU's curves by default with DolbyVisionFelCurves built in, so it's turned off here unless
        // both switches are on.
        options.foldsDolbyVisionFEL = dolbyVision && dolbyVisionFel
        // The page's Hardware decoding switch, for video that shows artefacts or stays black: off decodes in
        // software on the engine's software player, as on the Apple TV.
        if !hardwareDecoding { options.preferredDecodePath = .software }
        // The page's Software player cache: memory, disk, or the engine's own pick (disk on iOS).
        options.softwarePacketCacheStorage = softwarePacketCache
        openedInMemory = softwarePacketCache == .memory
        // Upscaling, as on the Apple TV. A video goes by the page's Anime upscaling and Upscale other video
        // (`upscaling`, asked per title): anime through the engine's line-art scaler, anything else its
        // automatic route, the device's super resolution for SD and Lanczos-3 for 720p (iOS 26 and later;
        // HDR, Dolby Vision, AirPlay and a screen no larger than the video keep their route). A live channel,
        // and a catch-up from a channel's archive, go by Upscale live channels instead, read at each load, so
        // a change takes effect from the next one tuned to; never line art, as a channel isn't taken for
        // anime. A trailer stays as it is.
        let channel = options.isLive || JSON.flag(message["catchUp"]) == true
        loadedChannel = channel
        // Not a channel AVPlayer reads itself, which no stage reaches.
        options.upscalesLowResolutionVideo = (channel ? upscalingLive && !onAVPlayer : upscaling) && !trailer
        let lineArt = !channel && upscalingAnime
        options.upscaleScaler = lineArt ? .lineArt : .automatic
        // AV1, VP9, VC-1 and the rest the device decodes itself reach an AirPlay TV as sound alone;
        // with this, they're re-encoded with the hardware encoder so the picture goes too.
        options.transcodesVideoForAirPlayReceiver = true
        // The subtitle it starts with is the app's pick, once its tracks are known (`pickSubtitle`).
        // Text subtitles AVPlayer can draw itself, where the app's own drawing can't go: the Picture in Picture
        // window and an AirPlay TV. Picked only there.
        options.prepareNativeSubtitles = true
        options.audioDelaySeconds = audioDelay
        // Which E-AC-3 tracks have Atmos, for their names and the statistics, confirmed in the background once the
        // video plays. Not on a catch-up: it opens the source a second time, which a panel may refuse.
        options.confirmAtmos = archive == nil
        // A video stopped keeps what it read on disk, so opening it again at once plays from there. One such video,
        // until the next or the app's end, in the space it had while playing. Not a trailer, which nobody resumes,
        // nor a torrent's or usenet release's, which the stream engine keeps itself.
        options.retainsSessionCacheAfterStop = !options.isLive && !trailer && !fromEngine && !url.isFileURL
        // A picture that stops while the sound goes on is put right where it is, a bounded number of times.
        options.nativeVideoFrameRecovery = true
        // A trailer AVPlayer can open plays on it as it is (`playsOnAVPlayer`), which reads the captions the
        // file carries, as on the Apple TV. The engine's remux to a playlist of its own leaves them out.
        if trailer && Self.playsOnAVPlayer(url) || options.isLive && onAVPlayer { options.nativeRemoteHLS = true }
        // As much of a live channel as the page's Live TV rewind asks for, from when it was tuned in, to
        // rewind and fast forward in (`liveRangeChanged`); Off keeps none, and the page shows no seek bar.
        // Bounded by the disk alone, as on the Apple TV: the engine keeps its live history within a
        // quarter of the free space, and an explicit budget lifts the 2 GiB it would also cap it at,
        // which an hour of an HD channel passes. A channel with a high bitrate, or a fuller device, keeps
        // less than it asks for, and the window shows what it holds.
        rewindsLive = options.isLive && liveRewindMinutes > 0
        if rewindsLive {
            options.dvrWindowSeconds = liveRewindMinutes * 60
            // The native route's history is the session's disk budget; the software player's, its ring's.
            options.sessionCacheByteBudget = Self.liveRewindByteBudget
            options.liveDVRByteBudget = Self.liveRewindByteBudget
        }
        if JSON.number(message["archiveOffsetS"]) == nil { lastLoad = message }
        dropFrames()
        // Not a catch-up's archive either: a second connection, which a panel allowing one may refuse or use to
        // break playback.
        // Nor a torrent's or usenet release's: reads elsewhere in the file would fetch it out of order.
        framesAllowed = !options.isLive && !sequential && archive == nil && !fromEngine
        generation += 1
        let current = generation
        loadTask?.cancel()
        recoveryWait?.cancel()
        recoveryWait = nil
        retryOnReturn = nil
        landing += 1
        archiveSeek = nil
        reopenedLoad = reopen
        restoringPicks = reopen
        loadedThisLoad = false
        mediaSinceReopen = false
        attemptReached = 0
        landingHold = landWithin != nil
        // Held to land, it doesn't start playing the minute's start before it; nor does one the page has paused,
        // which would let out a moment of its sound.
        options.autoplay = !landingHold && !wantsPaused
        // The Picture in Picture window's subtitles on the software player, which the engine draws itself. A negative
        // delay has it read them ahead on a second connection, so a catch-up goes without.
        engine.setSoftwareSubtitleDelay(archive == nil ? overlay.delay : 0)
        loadedURL = text
        loadedHeaders = headers
        indexTask?.cancel()
        indexTask = nil
        picker.cancel()
        // A reopened load goes on with the lines the page's sync asked for (`restorePicks`).
        if reopen { lines.pause() } else { lines.stop() }
        ownSubtitle = nil
        lastPickedOver = nil
        liveOnAVPlayer = onAVPlayer
        nudging = false
        positionHeld = false
        playingUpscaled = nil
        ended = false
        restarted = false
        lastStatus = nil
        // A reopened load keeps the seek bar's pictures: the same programme, the same places.
        if !reopen {
            thumbnails.clear()
            wantedThumbnail = nil
            newestThumbnail = nil
            madeThumbnail = false
            thumbnailMisses = 0
            firstThumbnailMiss = nil
            hasNoThumbnails = false
        }
        clearLiveRange()
        readBegan = ProcessInfo.processInfo.systemUptime
        overlay.clear()
        showVideo(true)
        mediaChanged()
        // A reopened load is the same video going on: the page sees it buffer where it was.
        state(reopen || landingHold ? ["idle": false, "buffering": true] : ["idle": false])
        AppLog.info("player", "load live=\(options.isLive) sequential=\(sequential) archive=\(archive != nil) from=\(Int(archiveOffset))s start=\(Int(startMs)) reopen=\(reopen) url=\(url.host ?? "?")")
        // A reopened load takes the page's audio pick by its stream index: the engine can't switch a straight
        // read's audio after the load. Its language goes first too, where the index isn't there.
        let audioIndex = reopen ? pageAudio.map { Int32($0) } : nil
        if reopen, let language = pageAudioLanguage, !language.isEmpty {
            options.preferredAudioLanguages = [language] + options.preferredAudioLanguages
        }
        // An add-on's live stream can come without saying so: anything that could be a playlist is asked first.
        // Played as a finished one, it has no live edge and AVPlayer gives up on it. The page says so for a channel,
        // and a catch-up, a trailer, a download and the stream engine's own are none. Not with the app away, as the
        // next episode loads with the screen off: iOS may suspend it while nothing plays (`loadAsLive` is left).
        let asks = !reopen && !options.isLive && !sequential && archive == nil && !trailer && !fromEngine
            && !url.isFileURL && UIApplication.shared.applicationState != .background && LiveHLS.mayBePlaylist(url)
        askingLive = asks
        askedStart = nil
        // Not the last video going on under this one's name meanwhile.
        if asks, engine.state != .idle {
            engine.deactivatesAudioSessionOnStop = false
            engine.stop()
        }

        loadTask = Task { [weak self] in
            guard let self else { return }
            if asks {
                let verdict = await LiveHLS.check(url, headers: headers)
                guard current == self.generation, !Task.isCancelled else { return }
                self.askingLive = false
                AppLog.info("player", "live check: \(verdict.reason)")
                if verdict.live {
                    var live = message
                    live["live"] = true
                    live["startMs"] = 0
                    return self.load(live)
                }
            }
            do {
                // A straight read can't start partway.
                let start = self.askedStart ?? startMs / 1000
                let from = start > 0 && !sequential ? start : nil
                try await self.engine.load(url: url, startPosition: from, options: options, audioSourceStreamIndex: audioIndex)
                guard current == self.generation else { return }
                if self.loadsOnAVPlayer {
                    AppLog.warn("player", "live: no sound identified on the engine's reader; loading again on AVPlayer")
                    return self.load(message, onAVPlayer: true)
                }
                self.applyTransport()
                self.loadedThisLoad = true
                // A catch-up the engine found it can only read straight through, which can't start partway:
                // its archive from the minute the page asked to start at, or has seeked to, landing on it.
                let wanted = self.askedStart ?? startMs / 1000
                if !reopen, !sequential, self.foundStraight, self.archive != nil, wanted > 1,
                   self.engine.currentTime + 1 < wanted {
                    AppLog.info("player", "catch-up: read straight through from its start; its archive from \(Int(wanted))s instead")
                    self.reopenArchive(at: wanted)
                    return
                }
                if reopen { self.restorePicks() } else { self.pickSubtitle() }
                self.applySkipLandings()
                if !reopen || !self.pageHeardLoaded {
                    self.pageHeardLoaded = true
                    // The page chooses from the tracks as it hears this. A change in them waits 50 ms to be sent: with
                    // none yet, it would turn off the subtitle just picked.
                    if !reopen { self.sendTracks() }
                    self.event("loaded")
                }
                self.reopenedFrom = nil
                self.playingUpscaled = options.upscalesLowResolutionVideo
                self.playingLineArt = lineArt
                if let within = self.landWithin {
                    // Paused at the minute's start until the read holds the place asked for.
                    self.landWithin = nil
                    self.engine.pause()
                    self.land(within: within)
                } else {
                    if self.wantsPaused { self.engine.pause() } else { self.engine.play() }
                    if reopen {
                        self.state(["buffering": self.engine.isBuffering, "paused": self.wantsPaused,
                                    "positionMs": JSON.finite((self.engine.currentTime + self.archiveOffset) * 1000)])
                    }
                }
                // A setting that changed while it loaded, after it had read it.
                self.applyUpscaling()
                if self.engine.isLive { self.nudgeFrozenLiveStart() }
            } catch is CancellationError {
                // A newer load took its place.
            } catch {
                guard current == self.generation else { return }
                if self.waitsForStream() { return }
                if self.loadSequentially() { return }
                if self.loadAsLive(error.localizedDescription) { return }
                if self.recoverCatchUp(error.localizedDescription) { return }
                self.end("error", error: error.localizedDescription)
            }
        }
    }

    /**
     * A reopened load: the page's picks as they were. Its added subtitles are added again in order, the page
     * keeping its ids for them where the engine's change (`addedSubtitles`), and its subtitle pick goes back;
     * its audio pick went in with the load. Then the page hears the tracks and picks, once. As on the Apple TV.
     */
    private func restorePicks() {
        for i in addedSubtitles.indices {
            addedSubtitles[i].engineID = engine.addExternalSubtitleTrack(addedSubtitles[i].track).id
        }
        switch pageSubtitle {
        case .track(let id)?:
            let index = engineSubtitleID(id)
            if engine.subtitleTracks.contains(where: { $0.id == index }) { engine.selectSubtitleTrack(index: index) }
        case .off?:
            engine.clearSubtitle()
        case nil:
            pickSubtitle()
        }
        if let audio = pageAudio, engine.activeAudioTrackIndex != audio {
            AppLog.info("player", "reopened: the page's audio track \(audio) came back as \(engine.activeAudioTrackIndex.map(String.init) ?? "none")")
        }
        AppLog.info("player", "reopened: \(addedSubtitles.count) added subtitles again")
        restoringPicks = false
        sendTracks()
        state(["subtitle": JSON.id(engine.activeSubtitleTrackIndex.map { pageSubtitleID($0) }),
               "audio": JSON.id(engine.activeAudioTrackIndex)])
        lines.resume()
    }

    /// The engine's id for a subtitle the page knows by `id`: an added one's now, the file's own as they are.
    private func engineSubtitleID(_ id: Int) -> Int {
        addedSubtitles.first { $0.pageID == id }?.engineID ?? id
    }

    /// The id the page knows the engine's subtitle `id` by.
    private func pageSubtitleID(_ id: Int) -> Int {
        addedSubtitles.first { $0.engineID == id }?.pageID ?? id
    }

    /**
     * The subtitle overlay's clock. An added subtitle runs on the programme's time, which a catch-up's archive
     * from a later minute starts after (`archiveOffset`); the file's own tracks run on its stream's, as the
     * engine's clock does. `active` is the track being picked, which the engine hasn't stored yet when its
     * sink runs. As on the Apple TV.
     */
    private func setOverlayTime(_ seconds: Double, active: Int?? = nil) {
        let index = active ?? engine.activeSubtitleTrackIndex
        let external = index.map { $0 >= AetherEngine.externalSubtitleTrackIDBase } ?? false
        overlayOffset = external ? archiveOffset : 0
        overlay.setTime(seconds + overlayOffset)
    }

    /// What the overlay's time is ahead of the engine's clock.
    private var overlayOffset = 0.0

    /// The overlay's time as AVPlayer has it this moment.
    private func overlayReading(playing: Bool) -> PictureClock.Reading? {
        // Not as it closes, as the player is asked nothing then.
        guard hasMedia else { return nil }
        return pictureClock.now(playing: playing).map { .init(seconds: $0.seconds + overlayOffset, rate: $0.rate) }
    }

    /// Whether a video is upscaled, as the page's player settings last said (Anime upscaling for anime,
    /// Upscale other video for the rest). A change while a video plays rebuilds it where it is, which the
    /// engine does without starting it over.
    private var upscaling = false
    /// What plays is anime, which takes the line-art scaler rather than the automatic route.
    private var upscalingAnime = false
    /// The page's Upscale live channels, read at each load of a channel or catch-up.
    private var upscalingLive = false
    /// What plays was loaded as a channel or catch-up, which a change of `upscaling` leaves alone.
    private var loadedChannel = false
    /// What the title playing was loaded or last rebuilt with; nil until a load finishes.
    private var playingUpscaled: Bool?
    private var playingLineArt = false

    private func setUpscaling(_ on: Bool) {
        upscaling = on
        applyUpscaling()
    }

    /// Brings the title playing in line with the setting. One still loading catches up once it has.
    private func applyUpscaling() {
        guard !loadedChannel, let current = playingUpscaled else { return }
        let on = upscaling
        let lineArt = upscalingAnime
        guard current != on || (on && lineArt != playingLineArt) else { return }
        playingUpscaled = on
        playingLineArt = lineArt
        // The engine's reload where it is can't pick up a straight read partway: a catch-up's archive again
        // from here, which reads the setting afresh.
        if catchUpReadsStraight { return reopenArchive(at: shownSeconds) }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.engine.reloadAtCurrentPosition {
                    $0.upscalesLowResolutionVideo = on
                    $0.upscaleScaler = lineArt ? .lineArt : .automatic
                }
            } catch {
                AppLog.warn("player", "upscaling not changed: \(error)")
            }
        }
    }

    /// When the lines of the file's own subtitles show, in milliseconds, by the engine's track id, read once from the
    /// container's index, which lists its subtitles in file order as the engine does. Paired by count alone, as the
    /// other apps pair theirs; one whose kinds differ may be off by a track, so it's logged.
    private func subtitleTimelines() async -> [Int: [(start: Double, end: Double)]]? {
        // A source read straight through, as a catch-up's archive is, isn't read a second time: it has no index
        // (MPEG-TS), and a panel allowing one connection may refuse the second or use it to break playback.
        guard archive == nil, JSON.flag(lastLoad?["sequential"]) != true else { return nil }
        guard let text = loadedURL, let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        let current = generation
        if indexTask == nil {
            let headers = loadedHeaders
            indexTask = Task {
                do { return try await SubtitleIndex.read(url: url, headers: headers) } catch {
                    AppLog.info("subtitles", "no subtitle index: \(error)")
                    return nil
                }
            }
        }
        guard let timelines = await indexTask?.value, !timelines.isEmpty, current == generation else { return nil }
        var own = engine.subtitleTracks.filter { !$0.isExternal }.sorted { $0.id < $1.id }
        // The page can ask before the engine has published its tracks.
        for _ in 0..<20 where own.isEmpty {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, current == generation else { return nil }
            own = engine.subtitleTracks.filter { !$0.isExternal }.sorted { $0.id < $1.id }
        }
        let listed = "index " + timelines.map(\.codec).joined(separator: ", ") + "; player " + own.map(\.codec).joined(separator: ", ")
        guard own.count == timelines.count else {
            AppLog.info("subtitles", "the file's index doesn't pair with its tracks: \(listed)")
            return nil
        }
        if !zip(own, timelines).allSatisfy({ SubtitleCodec.isPicture($0.codec) == $1.isPicture }) {
            AppLog.info("subtitles", "the file's index pairs by count, the kinds differing: \(listed)")
        }
        return Dictionary(uniqueKeysWithValues: zip(own, timelines).map { ($0.id, $1.lines) })
    }

    /**
     * A live channel's rewind window, for the page's seek bar over it, in whole seconds on the position's
     * axis. Sent as it changes; none while it's empty, which is also when AVPlayer reads a playlist with
     * no window of its own, nor for a channel loaded with the page's Live TV rewind Off (`rewindsLive`).
     */
    private func liveRangeChanged(_ range: ClosedRange<Double>?) {
        guard loadedURL != nil, !ended, engine.isLive else { return }
        let next = range.flatMap { r -> (start: Int, end: Int)? in
            guard rewindsLive, r.lowerBound.isFinite, r.upperBound.isFinite else { return nil }
            let start = Int(r.lowerBound.rounded(.up)), end = Int(r.upperBound.rounded(.down))
            // A second is enough, so the seek bar is there as soon as the channel is (as on the Apple TV).
            return end - start >= 1 ? (start, end) : nil
        }
        guard next?.start != lastLiveRange?.start || next?.end != lastLiveRange?.end else { return }
        let had = lastLiveRange != nil
        lastLiveRange = next
        if let next {
            state(["liveRange": ["startMs": Double(next.start) * 1000, "endMs": Double(next.end) * 1000]])
        } else if had {
            state(["liveRange": NSNull()])
        }
    }

    /// The page's seek bar runs over a channel's window, which goes with it.
    private func clearLiveRange() {
        guard lastLiveRange != nil else { return }
        lastLiveRange = nil
        state(["liveRange": NSNull()])
    }

    private func dropFrames() {
        let old = frames
        frames = nil
        framesAllowed = false
        framesIdle?.cancel()
        framesIdle = nil
        thumbnailRetry?.cancel()
        if let old { Task { await old.shutdown() } }
    }

    private func stop() {
        keepLastVideo("stopped")
        // The video's last place goes out before the page hears it's gone.
        flushPosition()
        askingLive = false
        picker.cancel()
        receiverSubtitles.reset()
        lines.stop()
        ownSubtitle = nil
        skipEnds = []
        dropFrames()
        recoveryWait?.cancel()
        recoveryWait = nil
        retryOnReturn = nil
        landing += 1
        archiveSeek = nil
        landWithin = nil
        landingHold = false
        reopenedLoad = false
        restoringPicks = false
        catchUpRecovery = nil
        pageURL = nil
        playingUpscaled = nil
        loadedHeaders = [:]
        indexTask?.cancel()
        indexTask = nil
        generation += 1
        loadTask?.cancel()
        loadTask = nil
        loadedURL = nil
        awaiting = nil
        // Another app's music or podcast goes on once the video stops; nothing else in the app plays sound. Not
        // with the app away: the page stops an episode before it loads the next, and iOS may refuse an app
        // in the background the sound it let go of.
        engine.deactivatesAudioSessionOnStop = UIApplication.shared.applicationState != .background
        pictureClock.letGo()
        engine.stop()
        overlay.clear()
        thumbnails.clear()
        clearLiveRange()
        showVideo(false)
        mediaChanged()
        state(["idle": true])
    }

    /// The speed the page asked for, up to what the engine plays at; 0 while the video doesn't play.
    private func applySubtitleRate() {
        overlay.setPlaying(rate: subtitlesPlaying ? shownSpeed : 0)
    }

    private func applyTransport() {
        engine.volume = muted ? 0 : Float(min(max(volume, 0), 1))
        if speed != 1 { engine.setRate(Float(speed)) }
    }

    private func change(_ message: [String: Any]) {
        var echo: [String: Any] = [:]
        if let paused = JSON.flag(message["paused"]) {
            wantsPaused = paused
            // Held to land, the load plays or stays paused as it lands (`endLandingHold`).
            if loadedURL != nil, engine.isSessionReady, !holding {
                paused ? engine.pause() : engine.play()
            } else {
                echo["paused"] = paused
            }
        }
        if let value = JSON.number(message["volume"]) {
            volume = value
            echo["volume"] = value
        }
        if let value = JSON.flag(message["muted"]) {
            muted = value
            echo["muted"] = value
        }
        if message["volume"] != nil || message["muted"] != nil {
            engine.volume = muted ? 0 : Float(min(max(volume, 0), 1))
        }
        if let value = JSON.number(message["speed"]), value > 0 {
            speed = value
            engine.setRate(Float(value))
            applySubtitleRate()
            nowPlaying.update(playing: engine.state == .playing)
            // The engine's most is 2x: the page shows the speed that plays.
            echo["speed"] = shownSpeed
        }
        if let audio = message["audio"] as? String, let id = Int(audio) {
            pageAudioLanguage = engine.audioTracks.first { $0.id == id }?.language
                ?? (pageAudio == id ? pageAudioLanguage : nil)
            pageAudio = id
            if catchUpReadsStraight {
                // A catch-up read straight through: the engine can't switch its audio, which would read it
                // again from its start, so its archive is asked for again where it is with the track picked.
                // A retry waiting takes the pick with it. As on the Apple TV.
                if recoveryWait == nil, !(loadedThisLoad && engine.activeAudioTrackIndex == id) {
                    AppLog.info("player", "catch-up: audio track \(id) picked; its archive again from \(Int(shownSeconds))s with it")
                    catchUpRecovery = nil
                    reopenArchive(at: shownSeconds)
                }
            } else {
                engine.selectAudioTrack(index: id)
            }
        }
        if let subtitle = message["subtitle"] {
            if subtitle is NSNull {
                pageSubtitle = .off
                picker.cancel()
                engine.clearSubtitle()
            } else if let text = subtitle as? String, let id = Int(text) {
                pageSubtitle = .track(id)
                picker.pick(engineSubtitleID(id))
            }
        }
        if let delay = JSON.number(message["subtitleDelayMs"]) {
            overlay.delay = delay / 1000
            applySubtitleReach()
            if archive == nil { engine.setSoftwareSubtitleDelay(delay / 1000) }
            // Where AVPlayer draws them: an AirPlay receiver, and its Picture in Picture window.
            engine.setNativeSubtitleDelay(delay / 1000)
        }
        if !echo.isEmpty { state(echo) }
    }

    private func addSubtitle(_ message: [String: Any]) {
        guard let text = message["url"] as? String, let url = Self.playable(text)
        else { return reject("only http(s) and downloaded subtitles load") }
        if let replace = JSON.number(message["replace"]).map({ Int($0) }) {
            // On an AirPlay receiver already, it's picked as it is: added afresh, the video would load again for it.
            if receiverSubtitles.shows(engineSubtitleID(replace)) {
                pageSubtitle = .track(replace)
                picker.cancel()
                return engine.selectSubtitleTrack(index: engineSubtitleID(replace))
            }
            engine.removeExternalSubtitleTrack(id: engineSubtitleID(replace))
            addedSubtitles.removeAll { $0.pageID == replace }
        }
        let language = (message["language"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let external = ExternalSubtitleTrack(
            url: url,
            name: message["title"] as? String,
            language: language,
            // The media's headers belong to its own server, not the subtitles'.
            httpHeaders: [:]
        )
        added(external, url: text)
    }

    /// A subtitle the page added: kept, to be added again after a reopened load, and picked.
    private func added(_ external: ExternalSubtitleTrack, url: String?) {
        let track = engine.addExternalSubtitleTrack(external)
        let pageID = nextAddedPageID
        nextAddedPageID += 1
        addedSubtitles.append(AddedSubtitle(pageID: pageID, engineID: track.id, track: external, url: url))
        pageSubtitle = .track(pageID)
        picker.cancel()
        engine.selectSubtitleTrack(index: track.id)
        // Put back with the rest once a reopened load has loaded (`restorePicks`).
        if !restoringPicks { sendTracks() }
    }

    /// The page never names a path to open, so a file it adds is written here first.
    private func addSubtitleFile(_ message: [String: Any]) {
        guard let name = message["name"] as? String else { return reject("subtitle file without a name") }
        let ext = (name as NSString).pathExtension.lowercased()
        guard ["srt", "vtt", "ass", "ssa", "sub", "sup"].contains(ext) else { return reject("\(name) is not a subtitle file") }
        guard let data = Data(base64Encoded: message["data"] as? String ?? "", options: .ignoreUnknownCharacters) else {
            return reject("\(name) could not be read")
        }
        guard data.count <= 10 << 20 else { return reject("\(name) is too big") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("subtitles", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        subtitleFiles += 1
        let file = folder.appendingPathComponent("\(subtitleFiles).\(ext)")
        do {
            try data.write(to: file)
        } catch {
            return reject("\(name) could not be saved")
        }
        added(ExternalSubtitleTrack(
            url: file,
            name: String(name.prefix(200)),
            formatHint: ext
        ), url: nil)
    }

    private func style(_ message: [String: Any]) {
        let gravity: AVLayerVideoGravity
        switch message["fit"] as? String {
        case "crop": gravity = .resizeAspectFill
        case "stretch": gravity = .resize
        default: gravity = .resizeAspect
        }
        // The page sends its style every frame while the controls lift the subtitles.
        if overlay.gravity != gravity {
            engine.videoGravity = gravity
            overlay.gravity = gravity
        }
        if let look = message["subtitles"] as? [String: Any] {
            var next = SubtitleLook(json: look)
            // The font file the page keeps (Settings > Subtitles > Font file), by the family it registered as.
            if let file = look["fontFile"] as? String, !file.isEmpty, let family = SubtitleFont.shared.family {
                next.fontFamily = family
            }
            if next != overlay.look { overlay.look = next }
        }
    }

    private func thumbnail(_ message: [String: Any]) {
        guard let url = message["url"] as? String else { return }
        // Without a position the page only readies the file, which the engine already has open.
        guard let positionMs = JSON.number(message["positionMs"]) else { return }
        // By the address the page asked for: a catch-up reads others of the same programme (`loadedURL`).
        guard url == pageURL else {
            send(["type": "player-thumbnail", "url": url, "src": NSNull()])
            return
        }
        // By the second, so the scrub row's neighbours and repeats come from what was made before.
        let second = Int(max(positionMs, 0) / 1000), showing = JSON.number(message["showingMs"])
        newestThumbnail = second
        // Asked for again within the second, it'd be made and sent twice.
        thumbnailRetry?.cancel()
        keepFramesOpen()
        if let made = thumbnails.get("\(second)") {
            wantedThumbnail = nil
            if showing != Double(second) * 1000 { sendThumbnail(url, second, made) }
            return
        }
        // The page then asks for no more, and lists the chapters without.
        if hasNoThumbnails { return send(["type": "player-thumbnail", "url": url, "src": NSNull()]) }
        wantedThumbnail = (url, second, showing, CACurrentMediaTime(), 0)
        pumpThumbnails()
    }

    private func sendThumbnail(_ url: String, _ second: Int, _ jpeg: Data) {
        // In the message itself, as upstream's Apple app sends it: the renderer has no address of the
        // app's to fetch it from.
        send(["type": "player-thumbnail", "url": url, "positionMs": Double(second) * 1000,
              "src": "data:image/jpeg;base64," + jpeg.base64EncodedString()])
    }

    /// The pictures' own reader holds a connection, so it closes when the page stops asking; the next ask opens it
    /// again, and the pictures made stay.
    private func keepFramesOpen() {
        framesIdle?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let frames = self.frames else { return }
                // One still being made: asked again later.
                if self.thumbnailBusy { return self.keepFramesOpen() }
                self.frames = nil
                Task { await frames.shutdown() }
            }
        }
        framesIdle = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 45, execute: item)
    }

    /// One keyframe at a time, always the latest one wanted.
    private func pumpThumbnails() {
        guard !thumbnailBusy, let wanted = wantedThumbnail else { return }
        wantedThumbnail = nil
        thumbnailBusy = true
        let current = generation
        Task { [weak self] in
            guard let self else { return }
            // The engine's position, which a catch-up archive opened partway starts from. A place before where
            // the address now playing starts isn't in what it holds: no picture, rather than its start's.
            let seconds = Double(wanted.second) - self.archiveOffset
            var image: CGImage?
            // The reader stood back for playback rather than failing.
            var yielded = false
            let began = CACurrentMediaTime()
            if self.engine.isLive {
                // From the channel's rewind window, on the software player too.
                image = await self.engine.liveScrubThumbnail(atSessionSeconds: Double(wanted.second), maxWidth: 320)
            } else if seconds >= 0, self.engine.supportsCacheBackedStills {
                image = await self.engine.scrubThumbnail(atSeconds: seconds, maxWidth: 320)
            }
            // Not held yet: from the source itself, over a reader of its own.
            if image == nil, current == self.generation, self.framesAllowed {
                if self.frames == nil { self.frames = self.engine.makeFrameExtractor() }
                switch await self.frames?.thumbnailOutcome(at: max(seconds, 0), maxWidth: 320) {
                case .image(let made): image = made
                case .yielded: yielded = true
                case .unavailable, nil: break
                }
            }
            // Off the main thread, where each held up the finger's scrub.
            var jpeg: Data?
            if let image {
                jpeg = await Task.detached(priority: .userInitiated) {
                    UIImage(cgImage: image).jpegData(compressionQuality: 0.7)
                }.value
            }
            self.thumbnailBusy = false
            if current == self.generation, let jpeg {
                self.thumbnails.put("\(wanted.second)", jpeg)
                self.madeThumbnail = true
                // Sent though a newer ask went past it, as on the Apple TV: the page asks for the next chapter's after
                // 5 s and still takes this one, else slow pictures all wait until it has been through the list. Not
                // past 14 s: the page forgets an ask after 15 and would give this to another chapter. Asked for
                // again while it was made, this answers both, as a second answer would go astray too.
                if self.wantedThumbnail?.second == wanted.second { self.wantedThumbnail = nil }
                // The seek bar's (`showingMs`) goes only while it's the newest: over a kept one sent since, it'd stay.
                let sends = self.newestThumbnail == wanted.second
                    || wanted.showingMs == nil && CACurrentMediaTime() - wanted.at < 14
                if sends, wanted.showingMs != Double(wanted.second) * 1000 {
                    self.sendThumbnail(wanted.url, wanted.second, jpeg)
                }
            } else if current == self.generation {
                self.retryThumbnail(wanted, yielded: yielded, timedOut: CACurrentMediaTime() - began >= 5)
            }
            self.pumpThumbnails()
        }
    }

    /**
     * No picture, which is mostly for now: the reader stands back while playback is short of data, and an open can
     * fail on the network. The newest is tried again a second later, up to 5 times, as on the Apple TV; standing back
     * doesn't count, and goes on until the reader closes unasked (`keepFramesOpen`). Where only what the player holds
     * gives any, once, as its buffer may be about to reach the place. Not live, which has none outside what it keeps.
     *
     * A video that has given none in 10 tries over 30 s has none, and the page is told so, as on the Apple TV: a
     * server that refuses a second connection isn't asked on and on. One that ran out of time (the engine stops a
     * picture's reading after 8 s) doesn't count: it says the link is busy, as a remux filling its buffer keeps it.
     */
    private func retryThumbnail(_ ask: ThumbnailAsk, yielded: Bool, timedOut: Bool) {
        var ask = ask
        if !yielded {
            ask.tries += 1
            if framesAllowed, !madeThumbnail, !timedOut {
                let now = CACurrentMediaTime(), first = firstThumbnailMiss ?? now
                firstThumbnailMiss = first
                thumbnailMisses += 1
                if thumbnailMisses >= 10, now - first >= 30 {
                    AppLog.info("thumbnails", "the file gave none")
                    hasNoThumbnails = true
                    wantedThumbnail = nil
                    return send(["type": "player-thumbnail", "url": ask.url, "src": NSNull()])
                }
            }
        }
        guard wantedThumbnail == nil, !engine.isLive, ask.tries < (framesAllowed ? 5 : 2) else { return }
        thumbnailRetry?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.wantedThumbnail == nil, self.frames != nil || !self.framesAllowed else { return }
                self.wantedThumbnail = ask
                self.pumpThumbnails()
            }
        }
        thumbnailRetry = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: item)
    }

    /// What plays, or with nothing playing, the last video as it stopped.
    var diagnostics: String {
        guard hasMedia else {
            return (["Engine: \(AppInfo.player)", "State: nothing playing"] + (lastVideo ?? [])).joined(separator: "\n")
        }
        return ([
            "Engine: \(AppInfo.player)",
            "State: \(engine.state)",
            // Whether Dialogue boost, Night mode, the channel cap and binaural reach the sound.
            "Audio shaping: \(shaping.summary) (\(engine.audioShapingState))"
                + (askedShaping.binaural && !output.takesBinaural ? "; binaural off: \(output.reason)" : ""),
        ] + PlayerReport.lines(engine, health: health, upscales: playingUpscaled == true)).joined(separator: "\n") + catchUpDiagnostics
    }

    /// A catch-up's breaks, the minutes skipped and the last few, newest last; nothing for a video without.
    private var catchUpDiagnostics: String {
        guard catchUpBreaks > 0 else { return "" }
        return (["", "Catch-up breaks: \(catchUpBreaks), \(catchUpSkippedMinutes) minutes skipped; last \(catchUpBreakLog.count), newest last:"]
            + catchUpBreakLog.map { "  " + $0 }).joined(separator: "\n")
    }
}

/**
 * Whether the output takes the binaural mix (Settings > Audio > Binaural for headphones): wired, Bluetooth
 * and USB headphones do. Headphones with Spatial Audio on (AirPods and Beats that have it) don't, as
 * they render surround themselves with Apple's head tracking, which a stereo mix would replace.
 * Speakers, AirPlay, HDMI and CarPlay don't.
 * The same rule as the tvOS app's.
 */
struct BinauralOutput: Equatable {
    let takesBinaural: Bool
    /// Why not, for the log; empty when it does.
    let reason: String

    /// Before the first read lands: no binaural, as for a route in transition.
    static let unread = BinauralOutput(takesBinaural: false, reason: "output not read yet")

    private static let headphones: Set<AVAudioSession.Port> = [.headphones, .bluetoothA2DP, .bluetoothLE, .usbAudio]
    /// Every `AVAudioSession` getter is a synchronous call to the audio server, which blocked the main thread
    /// 2.5 to 5.5 s while a route renegotiates (AetherEngine AE#1287), so the route is read here. Serial, so
    /// reads land in order.
    private static let queue = DispatchQueue(label: "aiostreams.binaural-output", qos: .utility)

    /// Reads the output off the main thread, then calls `then` on the main queue.
    static func read(then: @escaping (BinauralOutput) -> Void) {
        queue.async {
            let output = check(AVAudioSession.sharedInstance().currentRoute.outputs)
            DispatchQueue.main.async { then(output) }
        }
    }

    static func check(_ outputs: [AVAudioSessionPortDescription]) -> BinauralOutput {
        guard let port = outputs.first else { return BinauralOutput(takesBinaural: false, reason: "no output") }
        guard headphones.contains(port.portType) else {
            return BinauralOutput(takesBinaural: false, reason: "output is \(port.portType.rawValue)")
        }
        // By what the headphones do, not who made them: AirPods and Beats without Spatial Audio (AirPods 1st and 2nd
        // generation, Beats Solo3) or with it turned off in Control Center get binaural like any other headphones.
        if port.isSpatialAudioEnabled {
            return BinauralOutput(takesBinaural: false, reason: "\(port.portName) has Spatial Audio on")
        }
        return BinauralOutput(takesBinaural: true, reason: "")
    }
}
