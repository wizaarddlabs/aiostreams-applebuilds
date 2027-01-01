// swift-tools-version: 6.1

import PackageDescription

// AetherEngine with its optional components turned on, height channels included, re-exported for the
// apps under the same module name as Packages/AetherEngineFeatures, so their code is the same either way.
// Chosen with HEIGHT_CHANNELS=on (scripts/make-ipa.sh); public releases leave it off. XcodeGen can't set
// a package's traits, so the apps depend on this package instead, the way AetherEngine's docs suggest
// (docs/installation.md, "Optional components").
//
// - TrueHDObjectAudio: TrueHD Atmos with its height channels (LoadOptions.objectAudioRendering).
// - DTSXObjectAudio: DTS:X with its height channels (the same option).
// - DolbyVisionFelCurves: the curve fold. A Profile 7 FEL source's enhancement layer is folded into the
//   Profile 8.1 RPU on the native route, leaving every evaluation of the mapping to Apple's licensed
//   decoder; on whenever built in.
// - DolbyVisionStillReshaping: seek bar and chapter pictures of Dolby Vision Profile 5 (and AV1 Profile
//   10.0), which has no base layer to read them from. Without it such a video gives none. The engine
//   converts the frame itself, for these small stills only: playback stays with Apple's decoder.
//   Upstream's Apple apps build it in too.
//
// DualLayerDolbyVision, the engine's own FEL composer, stays off on purpose: it evaluates the RPU's
// MMR prediction and the enhancement layer itself, steps covered by live Dolby patents, and the engine
// recommends the curve fold over it for any distributed app.
//
// These components may be subject to third-party patent licensing; whoever builds and distributes the
// app with them is responsible for their own licensing.
let package = Package(
    name: "AetherEngineFeatures",
    platforms: [
        .iOS("17.4"),
        .tvOS("17.4"),
    ],
    products: [
        .library(name: "AetherEngineFeatures", targets: ["AetherEngineFeatures"]),
    ],
    dependencies: [
        .package(
            // Mickey's fork, as AIOStreamsTVOS plays through: upstream AetherEngine's main after 8.0.0 with his streaming
            // and audio fixes (its main).
            url: "https://github.com/mickey2266/AetherEngine",
            revision: "4b36f6d247d373712faac81f29dbd99835df156f",
            traits: ["TrueHDObjectAudio", "DTSXObjectAudio", "DolbyVisionFelCurves", "DolbyVisionStillReshaping"]
        ),
        // libass, for ASS and SSA subtitles drawn as styled (MIT; libass ISC, with FreeType,
        // HarfBuzz, FriBidi and fontconfig), prebuilt for iOS and tvOS.
        .package(url: "https://github.com/mihai8804858/swift-libass", exact: "1.4.0"),
    ],
    targets: [
        .target(
            name: "AetherEngineFeatures",
            dependencies: [
                .product(name: "AetherEngine", package: "AetherEngine"),
                .product(name: "SwiftLibass", package: "swift-libass"),
            ]
        ),
    ]
)
