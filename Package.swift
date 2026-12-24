// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Uros",
    platforms: [.macOS(.v15), .iOS(.v17)],
    products: [
        .library(name: "UrosCore", targets: ["UrosCore"]),
        .executable(name: "uros", targets: ["uros"]),
        .executable(name: "UrosApp", targets: ["UrosApp"]),
    ],
    dependencies: [
        // FluidAudio is the on-device speech engine that powers FluidVoice
        // (Parakeet TDT on CoreML / Apple Neural Engine). The Diarizer trait adds speaker labels;
        // TTS and the NeMo text-normalization engine stay out.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.17.7", traits: ["Diarizer"]),
        .package(url: "https://github.com/gonzalezreal/swift-markdown-ui", from: "2.4.1"),
    ],
    targets: [
        .target(
            name: "UrosCore",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "uros",
            dependencies: ["UrosCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "UrosCoreTests",
            dependencies: ["UrosCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "UrosApp",
            dependencies: ["UrosCore", .product(name: "MarkdownUI", package: "swift-markdown-ui")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
