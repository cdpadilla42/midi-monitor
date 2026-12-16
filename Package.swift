// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PianoListener",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "piano-listener", targets: ["PianoListener"])],
    targets: [
        .executableTarget(name: "PianoListener"),
        .testTarget(name: "PianoListenerTests", dependencies: ["PianoListener"])
    ]
)
