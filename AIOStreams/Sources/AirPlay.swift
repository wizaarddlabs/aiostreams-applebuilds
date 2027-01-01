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

    /// The video shows on a receiver.
    var active: Bool { engine.airPlayActive }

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
                self?.tellPage()
                self?.settle()
            }.store(in: &bag)
        engine.$airPlayPictureCanMoveToReceiver.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.settle() }.store(in: &bag)
        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.readRoute() }.store(in: &bag)
        readRoute()
    }

    /// Opens the system's list. An iPad points it at the button, whose place comes in the page's points.
    func pick(from button: CGRect?) {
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
        Self.queue.async {
            let port = AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }
            let found = port.map { Receiver(id: $0.uid, name: $0.portName) }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.receiver != found else { return }
                    self.receiver = found
                    self.settle()
                }
            }
        }
    }

    /**
     * Tells the engine whether the receiver shows video. One AVPlayer's video is on does; a title the device
     * decodes itself (AV1, VP9, interlaced or upscaled) would only send its sound, so there it goes by a video
     * having shown on that receiver before, or else asks.
     */
    private func settle() {
        guard let receiver else { return engine.setAirPlayReceiverShowsVideo(active) }
        if active, screens.insert(receiver.id).inserted {
            UserDefaults.standard.set(Array(screens), forKey: Self.screensKey)
        }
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
    func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated { self?.settle() }
        }
    }
}
