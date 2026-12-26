import AVFoundation
import MediaPlayer
import UIKit

/// The device's media volume and the screen's brightness, which swipes on the page's video set,
/// as the Android app's levels do. The volume is the system's, set through a volume view's slider,
/// the one way an app sets it; the brightness goes back to what it was when the page lets it go.
@MainActor
final class Levels {
    private let volumeView: MPVolumeView = {
        let view = MPVolumeView(frame: CGRect(x: -200, y: -200, width: 100, height: 40))
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        return view
    }()
    private var brightnessBefore: CGFloat?

    /// The volume view must be on screen for its slider to work, out of sight.
    func install(in root: UIView) { root.addSubview(volumeView) }

    var reading: [String: Any] {
        ["type": "levels", "volume": Double(AVAudioSession.sharedInstance().outputVolume),
         "brightness": Double(UIScreen.main.brightness)]
    }

    func set(_ level: String?, _ value: Double?) {
        switch level {
        case "volume":
            guard let value, let slider = volumeView.subviews.compactMap({ $0 as? UISlider }).first else { return }
            slider.value = Float(min(max(value, 0), 1))
            slider.sendActions(for: .valueChanged)
        case "brightness":
            if let value {
                if brightnessBefore == nil { brightnessBefore = UIScreen.main.brightness }
                UIScreen.main.brightness = CGFloat(min(max(value, 0), 1))
            } else if let before = brightnessBefore {
                UIScreen.main.brightness = before
                brightnessBefore = nil
            }
        default:
            break
        }
    }
}
