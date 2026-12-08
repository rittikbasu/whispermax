// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Engine",
    platforms: [.macOS("26.0")],
    products: [.library(name: "Engine", targets: ["Engine"])],
    targets: [
        .target(name: "Engine", resources: [.copy("Resources/EnglishWords.txt"), .copy("Resources/EnglishWordsNotice.txt")]),
        .testTarget(name: "EngineTests", dependencies: ["Engine"])
    ]
)
