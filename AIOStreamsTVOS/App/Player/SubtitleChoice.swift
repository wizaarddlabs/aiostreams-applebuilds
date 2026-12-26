#if canImport(AetherHost)
import AetherHost
#else
import AetherEngineFeatures
#endif
import Foundation

/// The page's subtitle mode, as its `player-load` names it.
enum SubtitleMode: String {
    case `default`, always, smart, forced, none
}

/**
 * Which of the file's own subtitles a video starts with, by the page's subtitle mode and its own rules (`chooseTracks`
 * in its `lib/playback/track-picks.ts`, `subtitleType` and `preferredSubtitle` in `lib/subtitles/tracks.ts`). The page
 * chooses again as it hears the video loaded, but tracks listed after that, as those of a stream AVPlayer reads itself
 * often are, are the app's to choose from alone.
 *
 * Built into both apps from here (the iPhone and iPad app's project.yml lists it).
 */
enum SubtitleChoice {
    /**
     * - `default`: only a default or forced track, one in the user's languages first;
     * - `always`: the first of the user's languages, or any track where they name none;
     * - `smart`: only a forced one where the audio is in one of the user's languages already;
     * - `forced`: only a forced one; `none`: none.
     *
     * A forced track is taken in the audio's language, else in one of the user's (a Signs & Songs track in English over
     * Japanese audio is that), else with no language; never in another, which would subtitle the film's foreign lines
     * in a language not chosen. Of several in a language, the user's best type.
     *
     * - Parameters:
     *   - tracks: the file's subtitles, those added to it left out here.
     *   - audio: the audio track playing.
     *   - languages: the user's subtitle languages, best first.
     *   - types: the user's subtitle types, best first, any left out after the rest.
     */
    static func pick(from tracks: [TrackInfo], audio: TrackInfo?, mode: SubtitleMode, languages: [String],
                     types: [String] = []) -> TrackInfo? {
        let tracks = tracks.filter { !$0.isExternal }
        let spoken = audio.flatMap { hasNoLanguage($0) ? nil : $0.language }
        let order = types.compactMap(Kind.init(rawValue:)) + Kind.allCases
        func rank(_ track: TrackInfo) -> Int { kind(of: track).flatMap { order.firstIndex(of: $0) } ?? order.count }
        func best(_ language: String?, _ pool: [TrackInfo]) -> TrackInfo? {
            guard let language else { return nil }
            return pool.filter { $0.language.map { sameLanguage($0, language) } ?? false }.min { rank($0) < rank($1) }
        }
        func inLanguages(_ pool: [TrackInfo]) -> TrackInfo? { languages.lazy.compactMap { best($0, pool) }.first }
        let forcedOnes = tracks.filter(isForced)
        let forced = best(spoken, forcedOnes) ?? inLanguages(forcedOnes) ?? forcedOnes.first(where: hasNoLanguage)
        switch mode {
        case .none:
            return nil
        case .forced:
            return forced
        case .always:
            return languages.isEmpty ? tracks.first { $0.isDefault } ?? tracks.first : inLanguages(tracks)
        case .smart:
            let understood = spoken.map { spoken in languages.contains { sameLanguage(spoken, $0) } } ?? false
            return understood ? forced : inLanguages(tracks) ?? forced
        case .default:
            return inLanguages(tracks.filter { $0.isDefault || isForced($0) })
                ?? tracks.first { $0.isDefault && !isForced($0) } ?? forced
        }
    }

    /// The kinds the user ranks, in the page's own order.
    private enum Kind: String, CaseIterable {
        case normal, sdh, forced, signs
    }

    /// The track's kind as the page tells them apart, nil for a commentary, which always comes last. Signs before
    /// forced, as files often flag a signs and songs track forced.
    private static func kind(of track: TrackInfo) -> Kind? {
        if track.isCommentary || says(track, "commentary") { return nil }
        if says(track, "signs?|songs?") { return .signs }
        if track.isForced || says(track, "forced") { return .forced }
        if track.isHearingImpaired || says(track, "sdh|cc|hearing[ -]impaired") { return .sdh }
        return .normal
    }

    /// A track the page counts as forced: flagged so, or titled forced, or signs or songs, which anime releases often
    /// leave unflagged; never a commentary.
    static func isForced(_ track: TrackInfo) -> Bool {
        let kind = kind(of: track)
        return kind == .forced || kind == .signs
    }

    private static func says(_ track: TrackInfo, _ words: String) -> Bool {
        track.name.range(of: "\\b(\(words))\\b", options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The track names no language, by none given or a code or word for none, as the page reads it. The engine passes
    /// these through unchanged.
    static func hasNoLanguage(_ track: TrackInfo) -> Bool {
        guard let language = track.language?.trimmingCharacters(in: .whitespaces).lowercased(), !language.isEmpty
        else { return true }
        return ["und", "zxx", "mis", "mul", "unknown", "undetermined"].contains(language)
    }

    /// `en` and `eng`, `ger` and `deu`, or `pt` and `pt-BR` (or `pt_BR`, as some muxers write it).
    static func sameLanguage(_ a: String, _ b: String) -> Bool {
        func base(_ tag: String) -> String {
            tag.lowercased().split { $0 == "-" || $0 == "_" }.first.map(String.init) ?? ""
        }
        let a = base(a), b = base(b)
        if a == b { return true }
        let first = short[a] ?? a, second = short[b] ?? b
        return first == second || within[first]?.contains(second) == true || within[second]?.contains(first) == true
    }

    /// Norwegian takes in both its written forms, and Tagalog Filipino, one language for a subtitle's purposes.
    private static let within: [String: Set<String>] = ["no": ["nb", "nn"], "tl": ["fil"]]

    /// The ISO 639-1 code by each of its ISO 639-2 forms, the bibliographic and the terminological where they differ.
    private static let short: [String: String] = {
        var short: [String: String] = [:]
        for language in languages.split(separator: ",") {
            let codes = language.split(separator: " ").map(String.init)
            for long in codes.dropFirst() { short[long] = codes[0] }
        }
        return short
    }()
    private static let languages = """
        aa aar, ab abk, ae ave, af afr, ak aka, am amh, an arg, ar ara, as asm, av ava, ay aym, az aze, ba bak, \
        be bel, bg bul, bi bis, bm bam, bn ben, bo bod tib, br bre, bs bos, ca cat, ce che, ch cha, co cos, cr cre, \
        cs ces cze, cu chu, cv chv, cy cym wel, da dan, de deu ger, dv div, dz dzo, ee ewe, el ell gre, en eng, \
        eo epo, es spa, et est, eu baq eus, fa fas per, ff ful, fi fin, fj fij, fo fao, fr fra fre, fy fry, ga gle, \
        gd gla, gl glg, gn grn, gu guj, gv glv, ha hau, he heb, hi hin, ho hmo, hr hrv, ht hat, hu hun, hy arm hye, \
        hz her, ia ina, id ind, ie ile, ig ibo, ii iii, ik ipk, io ido, is ice isl, it ita, iu iku, ja jpn, jv jav, \
        ka geo kat, kg kon, ki kik, kj kua, kk kaz, kl kal, km khm, kn kan, ko kor, kr kau, ks kas, ku kur, kv kom, \
        kw cor, ky kir, la lat, lb ltz, lg lug, li lim, ln lin, lo lao, lt lit, lu lub, lv lav, mg mlg, mh mah, \
        mi mao mri, mk mac mkd, ml mal, mn mon, mr mar, ms may msa, mt mlt, my bur mya, na nau, nb nob, nd nde, \
        ne nep, ng ndo, nl dut nld, nn nno, no nor, nr nbl, nv nav, ny nya, oc oci, oj oji, om orm, or ori, os oss, \
        pa pan, pi pli, pl pol, ps pus, pt por, qu que, rm roh, rn run, ro ron rum, ru rus, rw kin, sa san, sc srd, \
        sd snd, se sme, sg sag, sh hbs, si sin, sk slk slo, sl slv, sm smo, sn sna, so som, sq alb sqi, sr srp, \
        ss ssw, st sot, su sun, sv swe, sw swa, ta tam, te tel, tg tgk, th tha, ti tir, tk tuk, tl tgl, tn tsn, \
        to ton, tr tur, ts tso, tt tat, tw twi, ty tah, ug uig, uk ukr, ur urd, uz uzb, ve ven, vi vie, vo vol, \
        wa wln, wo wol, xh xho, yi yid, yo yor, za zha, zh chi zho, zu zul
        """
}
