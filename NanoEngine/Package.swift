// swift-tools-version: 6.0
// Cohere Transcribe 2.0 Nano on Metal: hand-written GPU kernels, no ML framework. See README.md.
import PackageDescription

let package = Package(
    name: "cohere-metal",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "CohereMetal", targets: ["CohereMetal"]),
    ],
    targets: [
        .target(
            name: "CohereMetal",
            // Copy a directory so Xcode preserves the source for runtime Metal compilation.
            resources: [.copy("ShaderSource")],
            // Bounds checks off in the hot loops that fill GPU buffers; the kernels themselves are compiled at runtime.
            swiftSettings: [.unsafeFlags(["-Ounchecked"])]
        ),
    ],
    swiftLanguageModes: [.v5]
)
