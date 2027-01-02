import CoreGraphics
import Foundation
import QuartzCore

/**
 * ASS and SSA drawn by the page: the renderer has libass of its own, which draws ahead of the video, on the graphics
 * chip and at the video's own frames, and is what upstream's Apple app draws them with. The app reads the lines with
 * the video, and hands them, the track's header, its fonts and the subtitles' clock over (`lib/hosts/shell/page-ass.ts`
 * in the page). The overlay says when: it draws them itself where the page can't.
 */
@MainActor
final class PageASS {
    /// Where the picture is and how to draw on it.
    struct Place: Equatable {
        /// In shares of the window, past its edges where the picture is cropped.
        var picture: CGRect
        /// The video's own size in pixels, zero until it's known.
        var video: CGSize
        var frameRate: Double?
        /// What the colours are multiplied by, 1 for as they are.
        var brightness: Double

        /// `rect` in `window`, both in the same coordinates; nil for one that's nowhere.
        init?(rect: CGRect, window: CGSize, video: CGSize, frameRate: Double?, brightness: Double) {
            guard rect.width >= 1, rect.height >= 1, window.width >= 1, window.height >= 1 else { return nil }
            picture = CGRect(x: rect.minX / window.width, y: rect.minY / window.height,
                             width: rect.width / window.width, height: rect.height / window.height)
            self.video = video
            self.frameRate = frameRate.flatMap { $0.isFinite && $0 >= 10 ? min($0, 120) : nil }
            self.brightness = min(1, max(0, brightness))
        }

        fileprivate var message: [String: Any] {
            [
                "picture": [
                    "x": Double(picture.minX), "y": Double(picture.minY),
                    "width": Double(picture.width), "height": Double(picture.height),
                ],
                "video": ["width": Double(video.width), "height": Double(video.height)],
                "frameRate": frameRate.map { $0 as Any } ?? NSNull(),
                "brightness": brightness,
            ]
        }
    }

    /// Messages for the page.
    var send: (([String: Any]) -> Void)?
    /// A line for the app's log.
    var log: (String) -> Void = { _ in }
    /// The page has said whether it can draw them (`player-ass-ready`).
    var readyChanged: () -> Void = {}

    private(set) var isReady = false
    /// The page has the track and draws it.
    private(set) var isOpen = false

    func setReady(_ ready: Bool) {
        guard ready != isReady else { return }
        isReady = ready
        // One that failed has let its track go already.
        if !ready { forget() }
        readyChanged()
    }

    // MARK: The track

    private var place: Place?
    /// What was sent, by time and words: the engine sends lines again under new ids after a rewind.
    private var said = Set<String>()
    private var orders = Set<Int>()
    private var nextOrder = PageASS.firstOrder
    /// Past the numbers files give their lines.
    private static let firstOrder = 1_000_000

    /// Another track, with none of its lines yet.
    func open(header: String, ssa: Bool, at place: Place) {
        forget()
        isOpen = true
        opened += 1
        self.place = place
        // MKV's header often ends in a NUL.
        let clean = header.replacingOccurrences(of: "\0", with: "")
        send?(["type": "player-ass", "header": clean, "ssa": ssa, "place": place.message])
        wanted = ASSFontNames.styles(clean)
        giveFonts()
        log("ASS subtitles drawn by the renderer")
    }

    func move(to next: Place) {
        guard isOpen, next != place else { return }
        place = next
        send?(["type": "player-ass-place", "place": next.message])
    }

    /// The page stops drawing.
    func close() {
        guard isOpen else { return }
        forget()
        send?(["type": "player-ass-end"])
    }

    private func forget() {
        isOpen = false
        place = nil
        clock = nil
        lag = nil
        said.removeAll()
        orders.removeAll()
        nextOrder = Self.firstOrder
        wanted.removeAll()
        given.removeAll()
    }

    // MARK: Its lines

    struct Event {
        /// As Matroska carries it: `ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text`. Several, one a line.
        let text: String
        let start: Double
        let end: Double
    }

    /// Those not sent before go.
    func feed(_ events: [Event]) {
        guard isOpen else { return }
        var fresh: [[String: Any]] = []
        var asks = false
        for event in events {
            for line in event.text.split(whereSeparator: \.isNewline) {
                // By the millisecond, as a line read again can come a hair off its first time.
                let start = (event.start * 1000).rounded(), end = max(start, (event.end * 1000).rounded())
                guard said.insert("\(start)|\(end)|\(line)").inserted else { continue }
                fresh.append(["text": ordered(line), "startMs": start, "endMs": end])
                for name in ASSFontNames.overrides(line) where wanted.insert(name).inserted { asks = true }
            }
        }
        guard !fresh.isEmpty else { return }
        send?(["type": "player-ass-events", "events": fresh])
        if asks { giveFonts() }
    }

    /// The line under a number no other has: the renderer's libass takes a second one with the same for a repeat and
    /// leaves it out, and many files number every line 0. A file's own numbers stay, as they say what goes over what.
    private func ordered(_ line: Substring) -> String {
        guard let comma = line.firstIndex(of: ",") else { return String(line) }
        if let order = Int(line[..<comma].trimmingCharacters(in: .whitespaces)),
           order >= 0, order < Self.firstOrder, orders.insert(order).inserted {
            return String(line)
        }
        defer { nextOrder += 1 }
        return "\(nextOrder)\(line[comma...])"
    }

    // MARK: Its clock

    /// What the page was last told, and when.
    private var clock: (seconds: Double, rate: Double, at: CFTimeInterval)?
    /// The engine's clock is read about every 0.1 s, a little late each time by a different amount. The page runs on
    /// from what it was told, so it's told again only for a reading ahead of that, or too far behind to be a late one.
    private static let ahead = 0.02
    private static let behind = 0.08
    /// The least any reading has been behind since `since`. A late reading is late by chance, so over `settling` one
    /// comes nearly on time: where even that one is behind, as after a video that took a moment to start, the page is
    /// that far early.
    private var lag: (least: Double, since: CFTimeInterval)?
    private static let settling = 1.0

    /// A reading of AVPlayer's own clock (`PictureClock`) this far from where the page has run to is told. It's right, so
    /// there's nothing to wait for.
    private static let exact = 0.004
    /// The sound's clock can run a hair off the device's.
    private static let sameRate = 0.005

    /// As `setClock`, for a time that is right as it's told.
    func setExactClock(_ seconds: Double, rate: Double) {
        guard isOpen, seconds.isFinite, rate.isFinite else { return }
        if let clock, abs(clock.rate - rate) < Self.sameRate {
            let page = clock.seconds + (CACurrentMediaTime() - clock.at) * clock.rate
            if abs(seconds - page) < Self.exact { return }
        }
        tell(seconds, rate: rate)
    }

    /// The subtitles' own time, their delay taken off, and the video's rate: 0 while it doesn't play. `exactly` for a
    /// change of the user's, however small.
    func setClock(_ seconds: Double, rate: Double, exactly: Bool = false) {
        guard isOpen, seconds.isFinite, rate.isFinite else { return }
        let now = CACurrentMediaTime()
        var seconds = seconds
        if !exactly, let clock, clock.rate == rate {
            let page = clock.seconds + (now - clock.at) * clock.rate
            let off = seconds - page
            let behind = rate > 0 ? Self.behind : 0.001, ahead = rate > 0 ? Self.ahead : 0.001
            if -behind < off && off < ahead {
                let least = min(lag?.least ?? .infinity, -off), since = lag?.since ?? now
                lag = (least, since)
                guard rate > 0, now - since >= Self.settling else { return }
                lag = nil
                guard least > Self.ahead else { return }
                seconds = page - least
            }
        }
        tell(seconds, rate: rate)
    }

    private func tell(_ seconds: Double, rate: Double) {
        lag = nil
        clock = (seconds, rate, CACurrentMediaTime())
        send?([
            "type": "player-ass-clock", "positionMs": seconds * 1000, "rate": rate,
            "atMs": Date().timeIntervalSince1970 * 1000,
        ])
    }

    // MARK: Its fonts

    private struct Font: Sendable {
        let name: String
        let data: Data
        /// nil for one that can't be read, which is given in case.
        let names: Set<String>?
    }

    private var fontKeys: [String] = []
    private var fonts: [Font] = []
    /// By their place in `fonts`.
    private var given = Set<Int>()
    /// The families the track has asked for so far.
    private var wanted = Set<String>()
    /// Of the fonts and of the track, so what was read or written for the last ones isn't given to the next.
    private var fontSet = 0
    private var opened = 0

    private static let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("ass-fonts", isDirectory: true)

    /// The playing file's attached fonts. The page is given those the track asks for, as it asks: an anime release can
    /// carry dozens, and most tracks use a few.
    func setFonts(_ files: [(name: String, data: Data)]) {
        let keys = files.map { "\($0.name)|\($0.data.count)" }
        guard keys != fontKeys else { return }
        fontKeys = keys
        fonts = []
        given.removeAll()
        fontSet += 1
        let set = fontSet
        guard !files.isEmpty else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            let read = files.map { Font(name: $0.name, data: $0.data, names: ASSFontNames.inside($0.data)) }
            await self?.fontsRead(read, set: set)
        }
    }

    private func fontsRead(_ read: [Font], set: Int) {
        guard set == fontSet else { return }
        fonts = read
        giveFonts()
    }

    private func giveFonts() {
        guard isOpen else { return }
        let giving = fonts.indices.filter { index in
            !given.contains(index) && (fonts[index].names.map { !$0.isDisjoint(with: wanted) } ?? true)
        }
        guard !giving.isEmpty else { return }
        given.formUnion(giving)
        let files = giving.map { (index: $0, font: fonts[$0]) }
        let set = fontSet, track = opened, folder = Self.folder
        Task.detached(priority: .userInitiated) { [weak self] in
            // Written once for each file played, however many tracks ask.
            let place = folder.appendingPathComponent(String(set), isDirectory: true)
            // Those of files played before go, as a release's can come to a hundred megabytes and more.
            for old in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
                // One numbered later is the next file's, where this ran late.
                guard let number = Int(old), number < set else { continue }
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(old))
            }
            try? FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            let paths = files.compactMap { file -> String? in
                let type = (file.font.name as NSString).pathExtension.lowercased()
                let url = place.appendingPathComponent("\(file.index).\(["ttf", "otf", "ttc", "otc"].contains(type) ? type : "ttf")")
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                if size == file.font.data.count { return url.path }
                return (try? file.font.data.write(to: url, options: .atomic)) == nil ? nil : url.path
            }
            await self?.fontsWritten(paths, set: set, track: track)
        }
    }

    private func fontsWritten(_ paths: [String], set: Int, track: Int) {
        guard isOpen, set == fontSet, track == opened, !paths.isEmpty else { return }
        send?(["type": "player-ass-fonts", "paths": paths])
        log("gave the renderer \(paths.count) of \(fonts.count) attached fonts")
    }

    init() {
        // The last run's, which could be taken for this one's.
        try? FileManager.default.removeItem(at: Self.folder)
    }
}

/// The names libass matches fonts by: what a script asks for, and what a font file is called inside.
enum ASSFontNames {
    /// A name as libass compares it: a vertical font's `@` dropped, case ignored.
    private static func key(_ name: String) -> String {
        var key = name.trimmingCharacters(in: .whitespaces)
        if key.hasPrefix("@") { key.removeFirst() }
        return key.lowercased()
    }

    /// The families a header's styles name (`[V4+ Styles]`, by its `Format:` line's Fontname column).
    static func styles(_ header: String) -> Set<String> {
        var names = Set<String>()
        var isStyles = false
        var column = 1
        for raw in header.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                isStyles = line.range(of: "styles", options: .caseInsensitive) != nil
            } else if isStyles, line.hasPrefix("Format:") {
                let fields = line.dropFirst("Format:".count).split(separator: ",", omittingEmptySubsequences: false)
                column = fields.firstIndex { $0.trimmingCharacters(in: .whitespaces).lowercased() == "fontname" } ?? 1
            } else if isStyles, line.hasPrefix("Style:") {
                let fields = line.dropFirst("Style:".count).split(separator: ",", omittingEmptySubsequences: false)
                if column < fields.count { names.insert(key(String(fields[column]))) }
            }
        }
        names.remove("")
        return names
    }

    /// The families a line's `\fn` tags name.
    static func overrides(_ line: Substring) -> [String] {
        guard line.contains("\\fn") else { return [] }
        return line.components(separatedBy: "\\fn").dropFirst().compactMap { rest in
            let name = key(String(rest.prefix { $0 != "\\" && $0 != "}" }))
            return name.isEmpty ? nil : name
        }
    }

    /// Each face's family, full, PostScript and typographic family names, from the file's `name` table; nil for a file
    /// that can't be read.
    static func inside(_ data: Data) -> Set<String>? {
        let bytes = [UInt8](data)
        func u16(_ at: Int) -> Int? {
            at >= 0 && at + 2 <= bytes.count ? Int(bytes[at]) << 8 | Int(bytes[at + 1]) : nil
        }
        func u32(_ at: Int) -> Int? {
            guard let high = u16(at), let low = u16(at + 2) else { return nil }
            return high << 16 | low
        }
        let collection = 0x7474_6366, nameTag = 0x6E61_6D65
        var faces = [0]
        if u32(0) == collection, let count = u32(8) { faces = (0..<min(count, 64)).compactMap { u32(12 + $0 * 4) } }
        var names = Set<String>()
        for face in faces {
            guard let tables = u16(face + 4),
                  let record = (0..<tables).map({ face + 12 + $0 * 16 }).first(where: { u32($0) == nameTag }),
                  let table = u32(record + 8), let count = u16(table + 2), let offset = u16(table + 4)
            else { continue }
            for i in 0..<count {
                let at = table + 6 + i * 12
                guard let platform = u16(at), let id = u16(at + 6), [1, 4, 6, 16].contains(id),
                      let length = u16(at + 8), let start = u16(at + 10) else { continue }
                let from = table + offset + start
                guard from >= 0, from + length <= bytes.count else { continue }
                let slice = Data(bytes[from..<(from + length)])
                let encoding: String.Encoding = platform == 1 ? .isoLatin1 : .utf16BigEndian
                if let text = String(data: slice, encoding: encoding) { names.insert(key(text)) }
            }
        }
        names.remove("")
        return names.isEmpty ? nil : names
    }
}
