// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Ciak",
    platforms: [.macOS(.v15)],
    dependencies: [
        // On-device speech recognition (Parakeet TDT v3 on Core ML) for clip
        // transcripts. No traits: speech recognition only, without text-to-speech,
        // diarization or the prebuilt text normalization library.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.7", traits: []),
    ],
    targets: [
        .executableTarget(
            name: "Ciak",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            path: "Sources/Ciak"
        ),
    ],
    // Swift 5 language mode: the capture code lives on a serial dispatch queue
    // and talks to AVFoundation delegates, which strict Swift 6 checking
    // cannot express without a lot of unchecked wrappers.
    swiftLanguageModes: [.v5]
)
