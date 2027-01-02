/**
 * How far the picture is ahead of the player's own time, in seconds of the video.
 *
 * Over HDMI, AVPlayer sends the video out early by what the TV and the receiver take, for it to be seen as its time
 * comes. The page's and the app's drawing isn't, so subtitles shown at the player's time came that much after the
 * picture: 45 to 95 ms, about 75 on average, over 13 cards filmed on a TV whose link reports 80.
 */
struct PictureLead {
    private var lead = 0.0
    private var stoodAt: Double?
    /// A video that stands and moves further than this was moved by a seek, not read a little late.
    private static let seek = 0.2

    /// For a reading of `seconds` at `rate`, with the picture sent `early` seconds early.
    mutating func at(_ seconds: Double, rate: Double, early: Double) -> Double {
        if rate > 0 {
            stoodAt = nil
            lead = early * rate
        } else {
            // What a pause leaves on screen stays. Where the video was moved while it stood, the picture is the one there.
            if let stoodAt, abs(seconds - stoodAt) > Self.seek { lead = 0 }
            stoodAt = seconds
        }
        return lead
    }
}
