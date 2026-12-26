import Foundation

/**
 * An Xtream catch-up address, in either shape panels serve:
 * - the path shape, as AIOStreams' Xtream addon writes one (`XtreamClient.archiveUrl` in
 *   packages/core/src/builtins/xtream/api.ts): `…/timeshift/<user>/<password>/<minutes>/<YYYY-MM-DD:HH-MM>/<stream>.ts`;
 * - the query shape many panels serve instead: `…/timeshift.php?username=…&password=…&stream=…&start=<YYYY-MM-DD:HH-MM>&duration=<minutes>`,
 *   its other parameters in any order. The script may be called anything with `timeshift` in its path,
 *   and the start `start`, `utc_start` or `starttime`, and the length `duration` or `minutes`, with the
 *   start in the same form.
 *
 * The archive addresses time rather than bytes, so a programme read straight through, as an origin that
 * answers byte ranges with other bytes has to be (AE#958), seeks by asking for it again from a later
 * minute. A minute is the finest start it takes.
 *
 * The start is in the server's own time zone, which the address doesn't name. Minutes are added to it as
 * they stand, which is right but across a change of the clocks in that zone, an hour a year.
 *
 * Built into both apps from here (the iPhone and iPad app's project.yml lists it).
 */
struct Timeshift: Equatable {
    /// The programme's length in seconds: the minutes the address asks for, which is what the panel sends, or where
    /// it names none the page's length.
    let length: Double
    /// The same in whole minutes, the last one counted whole.
    var minutes: Int { Int((length / 60).rounded(.up)) }
    /// Its start, as written, read as UTC so minutes add up as they stand.
    let start: Date
    private let shape: Shape

    private enum Shape: Equatable {
        /// Up to and including `/timeshift/<user>/<password>/`, and everything after the start: `/<stream>.ts`, with
        /// any more of the path and query a proxy or panel puts there.
        case path(prefix: String, suffix: String)
        /// The address with its query items as the panel encoded them; the items named `start` and
        /// `duration` here, which differ by panel, are replaced.
        case query(URLComponents, start: String, duration: String)
    }

    private static let pathPattern = try! NSRegularExpression(
        pattern: #"^(.*/timeshift/[^/]+/[^/]+/)(\d+)/(\d{4}-\d{2}-\d{2}:\d{2}-\d{2})(/.+)$"#
    )

    private static let format: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyy-MM-dd:HH-mm"
        return format
    }()

    /// - Parameter length: the programme's length in seconds as the page has it, for an address whose minutes
    ///   can't be read.
    init?(_ address: String, length: Double? = nil) {
        let known = length.flatMap { $0.isFinite && $0 >= 60 && $0 < 1e6 ? $0 : nil }
        if let path = Self.pathShape(address, or: known) {
            self = path
        } else if let query = Self.queryShape(address, or: known) {
            self = query
        } else {
            return nil
        }
    }

    private init(length: Double, start: Date, shape: Shape) {
        self.length = length
        self.start = start
        self.shape = shape
    }

    /// The minutes an address names, in seconds.
    private static func seconds(_ minutes: some StringProtocol) -> Double? {
        Int(minutes).flatMap { $0 > 0 ? Double($0) * 60 : nil }
    }

    private static func pathShape(_ address: String, or known: Double?) -> Timeshift? {
        let whole = NSRange(address.startIndex..., in: address)
        guard let match = pathPattern.firstMatch(in: address, range: whole), match.numberOfRanges == 5,
              let prefix = Range(match.range(at: 1), in: address),
              let minutes = Range(match.range(at: 2), in: address),
              let start = Range(match.range(at: 3), in: address),
              let suffix = Range(match.range(at: 4), in: address),
              let length = seconds(address[minutes]) ?? known,
              let begins = format.date(from: String(address[start]))
        else { return nil }
        return Timeshift(length: length, start: begins,
                         shape: .path(prefix: String(address[prefix]), suffix: String(address[suffix])))
    }

    /// The names panels give the start and the length in the query, in the order they are tried.
    private static let startNames = ["start", "utc_start", "starttime"]
    private static let durationNames = ["duration", "minutes"]

    /// A script with `timeshift` in its name (`timeshift.php`, `streaming/timeshift.php`, …), whatever else it is called.
    private static func queryShape(_ address: String, or known: Double?) -> Timeshift? {
        guard let parts = URLComponents(string: address),
              parts.percentEncodedPath.lowercased().contains("timeshift"),
              let items = parts.percentEncodedQueryItems,
              let startName = startNames.first(where: { item(named: $0, in: items) != nil }),
              let durationName = durationNames.first(where: { item(named: $0, in: items) != nil }),
              let start = value(startName, in: items).flatMap(format.date(from:)),
              let length = value(durationName, in: items).flatMap({ seconds($0) }) ?? known
        else { return nil }
        return Timeshift(length: length, start: start,
                         shape: .query(parts, start: startName, duration: durationName))
    }

    /// The query item called `name`, in whatever case the panel wrote it.
    private static func item(named name: String, in items: [URLQueryItem]) -> URLQueryItem? {
        items.first { $0.name.lowercased() == name }
    }

    /// One query item's value, decoded; panels may write the start's colon as `%3A`.
    private static func value(_ name: String, in items: [URLQueryItem]) -> String? {
        item(named: name, in: items)?.value?.removingPercentEncoding
    }

    /// The whole minute at or before `seconds` into the programme that it can be asked for from, in seconds, leaving
    /// at least a minute to play.
    func offset(for seconds: Double) -> Double {
        let minute = (max(seconds, 0) / 60).rounded(.down) * 60
        return min(minute, max(((length - 60) / 60).rounded(.down) * 60, 0))
    }

    /// The same programme from `offset` seconds into it (`offset(for:)`), to its end.
    func address(fromSeconds offset: Double) -> String { address(from: Int(offset / 60)) }

    /// The same programme from `offset` minutes into it, to its end; at least its last minute.
    func address(from offset: Int) -> String {
        let into = min(max(0, offset), minutes - 1)
        let from = Self.format.string(from: start.addingTimeInterval(Double(into) * 60))
        let left = minutes - into
        switch shape {
        case let .path(prefix, suffix):
            return "\(prefix)\(left)/\(from)\(suffix)"
        case let .query(original, startName, durationName):
            var parts = original
            // The rest as the panel encoded them, in their order.
            parts.percentEncodedQueryItems = original.percentEncodedQueryItems?.map { item in
                switch item.name.lowercased() {
                case startName: return URLQueryItem(name: item.name, value: from)
                case durationName: return URLQueryItem(name: item.name, value: String(left))
                default: return item
                }
            }
            return parts.string ?? original.string ?? ""
        }
    }

    /// What a catch-up address looks like, for the log: its shape, never its credentials.
    static func describe(_ address: String) -> String {
        guard let components = URLComponents(string: address) else { return "unreadable" }
        // Only words that say what kind of address it is; anything else (an account, a token, an
        // id) is starred out.
        let known: Set<String> = ["timeshift", "timeshift.php", "streaming", "live", "movie", "series", "api", "v1",
                                  "proxy", "stream", "hls", "play", "catchup", "archive", "videos"]
        let path = components.path.split(separator: "/").map { part in
            known.contains(part.lowercased()) ? String(part) : "*"
        }
        let names = (components.queryItems ?? []).map(\.name).joined(separator: ",")
        return "\(components.host ?? "?") /\(path.joined(separator: "/")) query[\(names)]"
    }
}
