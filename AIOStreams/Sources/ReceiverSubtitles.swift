import AetherEngineFeatures
import Combine
import Foundation

/**
 * The subtitle picked, on the AirPlay receiver. The app's own drawing stays on the device, so there AVPlayer
 * draws it, from the tracks listed in the stream as it was loaded. One added since, as a server's and a file's
 * are, isn't among them until the engine loads the video again where it is, which lists it with the rest.
 */
@MainActor
final class ReceiverSubtitles {
    private let engine: AetherEngine
    /// A receiver shows the video.
    private let onReceiver: () -> Bool
    /// The video can be loaded again where it is: not a channel, nor one read straight through.
    private let reloads: () -> Bool
    private let note: (String) -> Void
    /// The added subtitles in the stream, by the engine's ids.
    private var listed: Set<Int> = []
    /// Those the video was loaded again for, once each.
    private var tried: Set<Int> = []
    /// The receiver took the stream without its subtitles, as one not set to HDR does an HDR video's.
    private var takesNone = false
    private var looking: Task<Void, Never>?
    /// The video's being loaded again, which drops the subtitle and picks it again: nothing may stop that partway.
    private var reloading = false
    /// Which video it is, as another can take its place meanwhile.
    private var video = 0
    private var bag = Set<AnyCancellable>()

    /// A subtitle picked, and a receiver just picked, whose own change of address takes the engine 2 s.
    private static let afterPick: Duration = .milliseconds(300), afterReceiver: Duration = .seconds(3)
    private static let retry: Duration = .milliseconds(500)

    init(engine: AetherEngine, onReceiver: @escaping () -> Bool, reloads: @escaping () -> Bool,
         note: @escaping (String) -> Void) {
        self.engine = engine
        self.onReceiver = onReceiver
        self.reloads = reloads
        self.note = note
        // Each load lists the tracks it knows then. Read at once, before one is added after it.
        engine.$nativeSubtitleTracks.sink { [weak self] tracks in
            guard let self else { return }
            listed = tracks.isEmpty ? [] : Set(engine.subtitleTracks.filter(\.isExternal).map(\.id))
        }.store(in: &bag)
        engine.$activeSubtitleTrackIndex.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.look(after: Self.afterPick) }.store(in: &bag)
    }

    /// Another video, the same one opened again, or none.
    func reset() {
        looking?.cancel()
        looking = nil
        video += 1
        forget()
    }

    /// A receiver just picked, which may take what the last one didn't.
    func receiverPicked() {
        forget()
        look(after: Self.afterReceiver)
    }

    private func forget() {
        tried = []
        takesNone = false
    }

    /// Whether an added subtitle is on the receiver as it is, and needn't be added afresh.
    func shows(_ id: Int) -> Bool { onReceiver() && listed.contains(id) }

    /// Sees to it that the subtitle picked is on the receiver.
    private func look(after wait: Duration) {
        // Looked at again once it's done (`put`).
        guard !reloading else { return }
        looking?.cancel()
        looking = nil
        guard onReceiver(), engine.activeSubtitleTrackIndex != nil else { return }
        looking = Task { [weak self] in
            try? await Task.sleep(for: wait)
            // However long it takes to play: a slow start would otherwise leave the receiver without.
            while true {
                guard let self, !Task.isCancelled, onReceiver() else { return }
                if settled { return put() }
                try? await Task.sleep(for: Self.retry)
            }
        }
    }

    /// Not where the stream's own subtitles didn't go with it either: loaded again, it would go without again.
    private var takesSome: Bool { engine.nativeSubtitleRenditionsServed || engine.nativeSubtitleTracks.isEmpty }

    private var settled: Bool {
        (engine.state == .playing || engine.state == .paused) && !engine.isSeeking && !engine.isBuffering
    }

    private func put() {
        // AVPlayer shows the subtitles of a stream it reads itself, which asking here would take off.
        guard let id = engine.activeSubtitleTrackIndex, engine.videoRoute != .remoteBypass else { return }
        guard id >= AetherEngine.externalSubtitleTrackIDBase, !listed.contains(id),
              !takesNone, takesSome, !tried.contains(id), reloads() else {
            return show()
        }
        tried.insert(id)
        reloading = true
        let video = self.video
        note("added subtitle \(id) isn't in what the receiver plays; loading the video again where it is, with it")
        // A task of its own: `looking` is dropped for the next pick.
        Task { [weak self] in
            guard let self else { return }
            do { try await engine.reloadAtCurrentPosition() } catch { note("not loaded again for the receiver: \(error)") }
            reloading = false
            if video == self.video, onReceiver(), listed.contains(id), !engine.nativeSubtitleRenditionsServed {
                takesNone = true
                note("the receiver took the video without its subtitles")
            }
            // One picked meanwhile too, or the next video's.
            look(after: Self.afterPick)
        }
    }

    /// The engine asks for it only as the receiver is picked, which a video with no subtitle yet let pass.
    private func show() {
        if engine.nativeSubtitleSelectionState == .idle { engine.setNativeSubtitleRendering(true) }
    }
}
