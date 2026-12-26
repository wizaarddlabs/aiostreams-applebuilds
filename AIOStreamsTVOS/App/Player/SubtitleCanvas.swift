import CoreGraphics

/**
 * Where a disc's picture subtitles (PGS, DVB, DVD) go: their canvas as it lies on screen, as wide as the picture and
 * centred on it, so an encode with the black bars cut off (1920x800) doesn't squash them. The canvas is in the video's
 * coded pixels, which a DVD's 720x576 shown at 16:9 stretches, so it's stretched with them, as the engine's
 * `SubtitleImage.canvasSize` asks; by its width alone, a DVD's subtitles came out up to 42% too tall. One with the
 * shape of the picture on screen covers it, and so does none.
 *
 * Built into both apps from here (the iPhone and iPad app's project.yml lists it).
 */
enum SubtitleCanvas {
    /// - Parameters:
    ///   - coded: the video's own size in its pixels, as it's stored; zero when not known.
    ///   - video: the picture on screen.
    static func rect(_ canvas: CGSize, coded: CGSize, over video: CGRect) -> CGRect {
        guard canvas.width > 0, canvas.height > 0, video.width > 0, video.height > 0 else { return video }
        var height = canvas.height * video.width / canvas.width
        if abs(height / video.height - 1) < 0.02 { return video }
        if coded.width > 0, coded.height > 0 {
            height = video.height * (canvas.height * coded.width) / (canvas.width * coded.height)
        }
        return CGRect(x: video.minX, y: video.midY - height / 2, width: video.width, height: height)
    }
}
