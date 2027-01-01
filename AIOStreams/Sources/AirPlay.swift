import AetherEngineFeatures
import AVFoundation
import AVKit
import Combine
import UIKit

/**
 * The player's AirPlay button. The page draws it, so the system's list of receivers opens from an
 * `AVRoutePickerView` kept out of sight beneath the page, where the button is. AetherEngine sends the
 * video itself; what it can't tell is a TV from a speaker, as iOS gives both the same kind of output.
 */
@MainActor
final class AirPlay: NSObject {
    private struct Receiver: Equatable { let id: String, name: String }

    /// Goes beneath the page.
    let picker = AVRoutePickerView(frame: .zero)
    private let engine: AetherEngine
    private let send: ([String: Any]) -> Void
    /// Asks whether the receiver named shows the picture; false where nothing could be asked now.
    private let ask: (String, @escaping (Bool) -> Void) -> Bool
    private var receiver: Receiver?
    /// Receivers asked about since the app started, and what was said.
    private var answers: [String: Bool] = [:]
    /// Receivers a video has shown on, kept for the next launch.
    private var screens = Set(UserDefaults.standard.stringArray(forKey: AirPlay.screensKey) ?? [])
    private static let screensKey = "airplay.screens"
    /// Off the main thread, which reading the route can block for seconds while it changes (`BinauralOutput`).
    private static let queue = DispatchQueue(label: "aiostreams.airplay-route", qos: .utility)
    private var bag = Set<AnyCancellable>()
    /// The receiver's going, and a video's first moments on one, each waited out as a route changes hands.
    private var leaving: Task<Void, Never>?
    private var proving: Task<Void, Never>?
    private static let settles: Duration = .seconds(3)

    /// The video shows on a receiver.
    var active: Bool { engine.airPlayActive }
    /// The video went onto a receiver, or came back from one.
    var changed: (Bool) -> Void = { _ in }
    /// The screen is being mirrored or recorded. Mirrored to a receiver, it shows the picture already.
    var captured = false {
        didSet { if captured != oldValue { settle() } }
    }

    init(engine: AetherEngine, send: @escaping ([String: Any]) -> Void,
         ask: @escaping (String, @escaping (Bool) -> Void) -> Bool) {
        self.engine = engine
        self.send = send
        self.ask = ask
        super.init()
        picker.prioritizesVideoDevices = true
        picker.tintColor = .clear
        picker.activeTintColor = .clear
        picker.isUserInteractionEnabled = false
        picker.isAccessibilityElement = false
        picker.accessibilityElementsHidden = true
        picker.delegate = self
        engine.$airPlayActive.removeDuplicates().dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] on in
                AppLog.info("airplay", on ? "the video shows on a receiver" : "the video is back on the device")
                guard let self else { return }
                tellPage()
                if on { prove() } else { proving?.cancel() }
                settle()
                changed(on)
            }.store(in: &bag)
        engine.$airPlayPictureCanMoveToReceiver.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.settle() }.store(in: &bag)
        // The next title, which the last one's answer may not do for.
        engine.$state.map { $0 == .playing }.removeDuplicates().filter { $0 }.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.settle() }.store(in: &bag)
        // A receiver picked in Control Center comes with the app inactive, when nothing can be asked.
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.settleSoon() }.store(in: &bag)
        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.readRoute() }.store(in: &bag)
        readRoute()
    }

    /// Opens the system's list. An iPad points it at the button, whose place comes in the page's points.
    func pick(from button: CGRect?) {
        // Pressed again, a receiver said to take the sound only can be asked about again.
        if let receiver, answers[receiver.id] == false { answers[receiver.id] = nil }
        if let button { picker.frame = button }
        picker.layoutIfNeeded()
        guard let control = Self.control(in: picker) else {
            AppLog.warn("airplay", "the system's picker has no button to press")
            return
        }
        control.sendActions(for: .touchUpInside)
    }

    func tellPage() { send(["type": "airplay", "value": active]) }

    /// The picker has no call to open it, only the button it draws.
    private static func control(in view: UIView) -> UIControl? {
        for child in view.subviews {
            if let found = (child as? UIControl) ?? control(in: child) { return found }
        }
        return nil
    }

    private func readRoute() {
        Self.queue.async { [weak self] in
            let port = AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }
            let found = port.map { Receiver(id: $0.uid, name: $0.portName) }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.took(found) }
            }
        }
    }

    /// The route drops for a moment as a title is loaded again, and the engine loads one again when told that a
    /// receiver went: it's gone once it has stayed away.
    private func took(_ found: Receiver?) {
        guard let found else {
            guard receiver != nil, leaving == nil else { return }
            leaving = Task { [weak self] in
                try? await Task.sleep(for: Self.settles)
                guard let self, !Task.isCancelled else { return }
                leaving = nil
                receiver = nil
                settle()
            }
            return
        }
        leaving?.cancel()
        leaving = nil
        guard receiver != found else { return }
        receiver = found
        if active { prove() }
        settle()
    }

    /// Keeps the receiver as one that shows video, once a video has stayed on it: going from a TV to a speaker,
    /// the video is still said to be on a receiver as the speaker takes the sound.
    private func prove() {
        proving?.cancel()
        guard let receiver, !screens.contains(receiver.id) else { return }
        proving = Task { [weak self] in
            try? await Task.sleep(for: Self.settles)
            guard let self, !Task.isCancelled, active, leaving == nil, self.receiver == receiver else { return }
            screens.insert(receiver.id)
            UserDefaults.standard.set(Array(screens), forKey: Self.screensKey)
        }
    }

    private func settleSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated { self?.settle() }
        }
    }

    /**
     * Tells the engine whether the receiver shows video. One AVPlayer's video is on does; a title the device
     * decodes itself (AV1, VP9, interlaced or upscaled) would only send its sound, so there it goes by a video
     * having shown on that receiver before, or else asks.
     */
    private func settle() {
        let mirrored = captured && receiver != nil && !active
        engine.setScreenMirrored(mirrored)
        guard let receiver, !mirrored else { return engine.setAirPlayReceiverShowsVideo(active) }
        let shows = active || screens.contains(receiver.id) || answers[receiver.id] == true
        engine.setAirPlayReceiverShowsVideo(shows)
        guard !shows, answers[receiver.id] == nil, engine.airPlayPictureCanMoveToReceiver else { return }
        let asked = ask(receiver.name) { [weak self] yes in
            self?.answers[receiver.id] = yes
            self?.settle()
        }
        // Not asked again while it's up.
        if asked { answers[receiver.id] = false }
    }
}

extension AirPlay: @preconcurrency AVRoutePickerViewDelegate {
    /// What couldn't be asked over the list can be now.
    func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) { settleSoon() }
}
