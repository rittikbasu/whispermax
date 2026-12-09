// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NanoEngineGoldenTests",
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(name: "NanoEngine", path: ".."),
        .package(path: "../../Engine"),
    ],
    targets: [
        .testTarget(name: "NanoEngineGoldenTests", dependencies: [
            .product(name: "CohereMetal", package: "NanoEngine"),
            .product(name: "Engine", package: "Engine"),
        ]),
    ]
)
