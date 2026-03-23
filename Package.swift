// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TranscribeGUI",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "TranscribeGUI", targets: ["TranscribeGUI"]),
    ],
    targets: [
        .executableTarget(
            name: "TranscribeGUI",
            path: "Sources/TranscribeGUI"
        ),
    ]
)
