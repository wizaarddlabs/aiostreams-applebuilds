// swift-tools-version: 6.1

import PackageDescription

/*
 * AetherEngine, for the app to link, pinned to one commit: the engine ships
 * its FFmpeg build with it, and the app is tested against one.
 *
 * The commit is pins.env's, in the repository's root, which both apps share: change it there and run
 * scripts/pins.py, which writes it here, in the iOS packages and in both apps' licence links.
 *
 * The commit is on the app's fork's `native-subtitle-delay` (mickey2266/AetherEngine). It hands a start's and a seek's
 * first subtitle lines over as they're read, where they waited up to 0.5 s for the next round, and no longer loses some
 * of the lines that start together when a round falls between them. Before it (db62679b), upstream's release 8.1.0 merged
 * into the fork's commits. 8.1.0 fixes AirPlay to an Apple TV in SDR, of AV1, picked during a seek and where iOS doesn't
 * report the receiver (#1541 to #1547), replaces a connection too slow for the video (AE#1504, in place of the fork's own
 * check), plays 8K HEVC on the software player instead of the app being ended, and plays the base layer of Dolby
 * Vision profiles with no route. The fork adds `setNativeSubtitleDelay(_:)`. Before it, the fork's `main` (675d1105): the fork's seven commits on top of
 * upstream's main after 8.0.0 (af4b610b, unreleased). The history before that, which the hashes below are from, is the
 * fork's `archive/main-before-cleanup`. After 8.0.0, passthrough goes silent rather than noisy when the output is on
 * the wrong clock, a title after decoded Atmos waits up to 3.5 s for tvOS to let go of Dolby MAT (AE#1302), HDR10+ is
 * found behind early TrueHD (#1537), and a slow dead live channel is given up on (#1520). In 8.0.0, playback goes on
 * when the Apple TV gets its HDMI output back, a seek on the software player
 * no longer stalls the interface, 23.976 and 24 fps MKVs run evenly there, a long source outage no longer freezes the
 * video minutes later, Atmos stays when a title starts on centre dialogue, and live channels keep sound and picture
 * together over clock restarts. FFmpeg comes from FFmpegBuild-SPM (4.5.0, with H.266), a smaller download, and
 * `AetherEngine()` no longer throws. `convertsHDR10PlusToDolbyVision` is new, for the page's Convert HDR10+ to Dolby
 * Vision switch (off by default, `AetherPlayer.options`). Its other new `LoadOptions` (`audioBitstreamIgnoresDialnorm`,
 * `resumeSnapBackSeconds`, `liveStartAudioLeadSeconds`) are off and the app doesn't use them.
 * Before it, the fork's `main` (38a9534f): ASS subtitles in the software
 * player's Picture in Picture window, which iPhone and iPad have, are plain text, where they were the raw event line.
 * Before it, the fork's `main` (96973c6d) was upstream's release 7.87.0 merged into
 * the fork's commits, which keep its 32 MB forward-seek read. Since the last pin, 7.86.0 and 7.87.0 add prewarming at
 * a resume point, one Picture in Picture window across items, Dolby Vision on the software host, TrueHD on time after
 * a seek, Atmos and DTS:X that stay with the picture after missing packets, CEA-708 captions and fewer requests for
 * seeks in MKVs without Cues. Before it, the fork's `main` (89cda4a4) was upstream's main (b6c9c1bb, unreleased)
 * merged into the fork's commits. In it, an MKV without Cues resumes and seeks by its clusters' timestamps
 * rather than reading the file up to the target (AE#1320), and Fill or a zoom keeps the line-art scaler on an upscaled
 * title. `LoadOptions.upscaleYieldsToAtmos`, off, is new and the app doesn't use it. Before it, the fork's `main`
 * (53112c2d) was upstream's main (d387daa7, unreleased) merged into the fork's commits. In it, a Dolby Vision title that plays on the software player, as one
 * with bitstream passthrough does, keeps its Dolby Vision (#1386), and a passthrough title goes on decoded after
 * tvOS's audio service crashed, where it ended with an error (#1393, AE#1302). Before it, the fork's `main` (bc7eb7f7)
 * was upstream's main (14cde3c5, unreleased) merged into the fork's commits. In it, Remote IO's media clock property is only compiled with the
 * `BitstreamMediaClock` trait, which this package turns on (below), and stereo bitstreams can get the HDMI clock
 * from a short silent Atmos clip instead. With the property set, as the app sets it, stereo skips that clip. A
 * decoded title loaded right over a bitstream title also gets the old sample rate back (#1384, AE#1302). Before it,
 * the fork's `main` (e31114e1) was upstream's main (ffc58046, unreleased) merged into the fork's commits. In it,
 * Play/Pause on the Siri Remote resumes a paused bitstream title
 * (#1385), and a seek out of the buffer on open-GOP MP4 keeps the clock on the picture (#1379). Remote IO's media
 * clock stays opt-in, and the app still asks for it for passthrough. Before it, the fork's `main` (7ba8b911) was
 * upstream's main (6d693374, unreleased) merged into the fork's commits. That leaves Remote IO's undocumented media clock unset unless
 * `LoadOptions.audioBitstreamMediaClock` asks for it, which the app does for passthrough, adds
 * `audioBitstreamDecodesDTSX`, off (#1377, AE#1302), and has segments reused after a stop report their frame times
 * without shifting the clock (#1378, AE#1319). Before it, the fork's `main` (b9f45e43) was upstream's main after
 * 7.85.0 (d2696427, unreleased) merged into the fork's commits. That adds TrueHD passthrough bursts kept
 * back to back, which ends the soundbar's dropouts at the same spots of a film (#1371, AE#1302), DTS-HD over
 * eight channels falling back to stereo DTS-HD when the session refuses eight, eight channels held on a route
 * that falls back to stereo (#1374), raw live MPEG-TS that arrives in bursts joined deep enough not to stall,
 * the audio session let go when the host drops the engine right after stopping, and the fork's capture decode
 * and side reader kept off the cooperative pool (#1359, #1360). Before it, the fork's `main` (c5724a71) was
 * upstream's 7.85.0 prep (e8c8a134, untagged) merged into the fork's commits. That adds software 7.1's side and rear surround kept
 * in order (#1309), an item that dies before its first frame revived at the session's position (AE#1338), a seek
 * after the end leaving .ended (AE#1353), SDR frames on the software route in the colour space of their tags, and
 * line-art upscaling modes and frame capture (AE#1317, AE#1318), which the app doesn't use. Before it, the fork's
 * `main` (90b5ed47) followed a51c061a: upstream's main after 7.84.0
 * (9fd083d2, unreleased) merged into the fork's commits below. It adds live catch-up to the edge after a stall
 * or an outage (AE#1304, on by default for live through the loopback), unidentified audio tracks left out of
 * the list (AE#1301), the scrub's HDR tone mapper freed off the main actor (AE#1307), FFmpegBuild 4.2.2 and
 * the picture area survey (AE#1260, off unless asked). Before it, the fork's `main` (54b82725) was upstream's
 * 7.84.0 (da31ca6a) merged into the fork's commits below. 7.84.0 adds the experimental bitstream passthrough to the receiver
 * (`LoadOptions.audioBitstreamPassthrough`, the page's (Experimental) Bitstream passthrough switch; FFmpegBuild
 * 4.2.0 for its spdif muxer) and gapless audio-only preloading (AE#1288), which the app doesn't use.
 * Before it, the fork's `main` (efe29cc2) was:
 * upstream's main after 7.83.1 (700ee764, unreleased) with the fork's own commits
 * below merged in (their hashes on `aiostreams-7.83.0` in brackets). Since 7.83.1
 * upstream fixes a second seek while the first still loads on the software path,
 * reads the audio route off the main thread (AE#1287), decodes seek-bar stills
 * faster and fixes RealVideo timestamps (FFmpegBuild 4.1.4). 7.83.1 lets Play/Pause
 * resume during the Atmos stream's pause grace (AE#1284) and restarts the reader at
 * the gap after a seek onto cached video (PR #1282). 7.82.0 lets the
 * fill area fit the view, adds EWA Lanczos upscaling and keeps Atmos heights
 * under night mode and dialogue lift; 7.83.0 adds opt-in per-load VOD start and
 * seek options, a declared picture area, projection, recording from behind the
 * live edge, starts and seeks sooner on slow links (an adaptive forward limit
 * among them), finishes SD upscaling with Lanczos-3 instead of MetalFX, and
 * moves to FFmpegBuild 4.1.3. No public symbol the app uses changed.
 * - 034f8cd6 (a9db7db1): the engine's software player (interlaced H.264 and the like)
 *   labelled 7.1 MPEG_7_1_C, which put the side and rear surrounds in each
 *   other's speakers; it now labels it WAVE_7_1 (Dolby's TrueHD 7.1 channel
 *   check on a Samsung HW-Q990F). The AVPlayer route's FLAC bridge was right
 *   as upstream has it.
 * - d68844d9 (c219a4b8): for remuxes, a 64 MB read-ahead window and 128 MB ranges (were
 *   16 MB and 32 MB); `confirmsAtmosOnHeldSourceConnection`, so the Atmos
 *   confirmation runs on a held connection too, which the app menu sets.
 *   Its replacement of slow connections is upstream's since 8.1.0.
 * - 75a4d668 (7fd1e222): the silent Atmos stream the engine plays beside a rendered
 *   TrueHD Atmos or DTS:X bed stops while the picture-in-picture window
 *   shows, as the bed played nothing in the window beside it.
 * - 0b2de1c8 (12973216): a forward seek past the read-ahead is read through the live
 *   connection up to what the link delivers in a new request's first-byte time
 *   (8 to 32 MB, was a fixed 8 MB), where upstream's adaptive limit doesn't pick a
 *   shorter one; `prefetchLandings(atSeconds:)`, which holds
 *   the bytes a skip lands on ahead of the skip, from the page's skip segments.
 * - 0596e81a (5494e53a): a VOD `.m3u8` / `.m3u` whose loopback open fails, for any
 *   reason but the origin's refusal, takes the AE#154 reroute onto AVPlayer. Apple's trailer CDN
 *   (play-edge.itunes.apple.com) answers its playlist differently each time, so the reader caught it
 *   "answering byte ranges with other bytes" (or FFmpeg read invalid data) before it saw `#EXTM3U`.
 * Back to an upstream version once those are released there.
 *
 * TrueHD Atmos and DTS:X object rendering (`TrueHDObjectAudio`,
 * `DTSXObjectAudio`) are built in, for the page's Object audio switch (off by
 * default, `AetherPlayer.options`); TrueHD brings LibTrueHD with it. Without
 * the switch the app plays TrueHD and DTS-HD as 7.1 PCM, as Infuse does.
 * `DolbyVisionFelCurves` is built in too, for the page's Dolby Vision profile 7
 * FEL switch (off by default, `AetherPlayer.options`): the engine's fold of a
 * FEL enhancement layer into the profile 8.1 curves is on by default with that
 * trait, so the app turns it off unless the switch is on. `BitstreamMediaClock`
 * is built in too: it compiles Remote IO's undocumented clock property, which
 * `audioBitstreamMediaClock` sets for passthrough. Without the trait TrueHD
 * decodes and DTS-HD goes in stereo. It is not a public API, which is fine for
 * a sideloaded app but not for an App Store build. `DolbyVisionStillReshaping`
 * is built in for the seek bar and chapter pictures of Dolby Vision profile 5,
 * which has no base layer to read them from: without it such a video gives
 * none. The other optional component (Dolby Vision dual layer) stays off. XcodeGen can't set a package's traits, which is why this package exists.
 */
let package = Package(
    name: "AetherHost",
    platforms: [.tvOS("17.4")],
    products: [
        .library(name: "AetherHost", targets: ["AetherHost"]),
    ],
    dependencies: [
        .package(url: "https://github.com/mickey2266/AetherEngine", revision: "db520d4fd60856f7eab4fa7bce1934625b0db589",
                 traits: ["TrueHDObjectAudio", "DTSXObjectAudio", "DolbyVisionFelCurves", "BitstreamMediaClock",
                          "DolbyVisionStillReshaping"]),
    ],
    targets: [
        .target(
            name: "AetherHost",
            dependencies: [.product(name: "AetherEngine", package: "AetherEngine")]
        ),
    ]
)
