// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Ciak",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(name: "Ciak", path: "Sources/Ciak"),
    ],
    // Swift 5 language mode: the capture code lives on a serial dispatch queue
    // and talks to AVFoundation delegates, which strict Swift 6 checking
    // cannot express without a lot of unchecked wrappers.
    swiftLanguageModes: [.v5]
)
