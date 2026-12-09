// swift-tools-version: 6.0
// Cohere Transcribe 2.0 Nano on Metal: hand-written GPU kernels, no ML framework. See README.md.
import PackageDescription

let package = Package(
    name: "cohere-metal",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "CohereMetal", targets: ["CohereMetal"]),
        .executable(name: "cohere-metal", targets: ["cohere-metal"]),
    ],
    dependencies: [
        // The golden test uses the same audio converter and tokenizer as the frozen benchmark.
        .package(url: "https://github.com/altic-dev/FluidAudio.git", revision: "386f7195670b77f2954c7ee143ec63fcb50b6c3b"),
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.3.0"),
        .package(path: "../Engine"),
    ],
    targets: [
        .target(
            name: "CohereMetal",
            // Copy a directory so Xcode preserves the source for runtime Metal compilation.
            resources: [.copy("ShaderSource")],
            // Bounds checks off in the hot loops that fill GPU buffers; the kernels themselves are compiled at runtime.
            swiftSettings: [.unsafeFlags(["-Ounchecked"])]
        ),
        .executableTarget(name: "cohere-metal", dependencies: ["CohereMetal"]),
        .testTarget(name: "NanoEngineGoldenTests", dependencies: [
            "CohereMetal",
            .product(name: "Engine", package: "Engine"),
            .product(name: "FluidAudio", package: "FluidAudio"),
            .product(name: "Tokenizers", package: "swift-transformers"),
        ]),
    ],
    swiftLanguageModes: [.v5]
)
