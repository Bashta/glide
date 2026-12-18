// swift-tools-version:6.2
import PackageDescription

// Read by Swift 6.2 and later toolchains instead of Package.swift. Identical except that FluidAudio is built
// with no traits: speech recognition only, without its TTS and diarizer subsystems and its bundled text
// normalization engine (a prebuilt binary). Keep the two manifests in sync.

let package = Package(
    name: "Glide",
    platforms: [.macOS(.v14)],
    targets: [
        // Pure logic: action language, Claude stream protocol, prompt, agent loop. No AppKit. Builds on Linux too.
        .target(
            name: "GlideCore",
            path: "Sources/GlideCore"
        ),
        .testTarget(
            name: "GlideCoreTests",
            dependencies: ["GlideCore"],
            path: "Tests/GlideCoreTests",
            exclude: ["Fixtures"]
        ),
    ],
    // Same language mode as Package.swift (tools 5.9).
    swiftLanguageModes: [.v5]
)

// The app needs AppKit and Apple's speech and capture frameworks, so it is left out on other platforms.
#if os(macOS)
package.products.append(.executable(name: "Glide", targets: ["Glide"]))
package.dependencies.append(
    // On-device speech recognition (Cohere Transcribe 2.0 Nano on the Neural Engine). Apache-2.0.
    // Pinned to the commit that adds the 2.0 v5 decoder with precomputed cross-attention K/V (#1237),
    // on top of the v3 encoder / v4 decoder `x * x` re-exports (#1242) of v0.18.7.
    .package(url: "https://github.com/FluidInference/FluidAudio.git", revision: "e2097ea7cca9e1457c927d16e3aea97053f0e3b0",
             traits: []),
)
package.targets += [
    // The macOS app: perception (AX + ScreenCaptureKit), actuation (CGEvent), overlay, panel, voice.
    .executableTarget(
        name: "Glide",
        dependencies: [
            "GlideCore",
            .product(name: "FluidAudio", package: "FluidAudio"),
        ],
        path: "Sources/Glide",
        linkerSettings: [
            .linkedFramework("AppKit"),
            .linkedFramework("ApplicationServices"),
            .linkedFramework("ScreenCaptureKit"),
            .linkedFramework("Speech"),
            .linkedFramework("AVFoundation"),
            .linkedFramework("Carbon"),
            .linkedFramework("CoreImage"),
            .linkedFramework("CoreML"),
        ]
    ),
    // Pure command-bar logic in the app target (anchors, surfaces, timing).
    .testTarget(
        name: "GlideUITests",
        dependencies: ["Glide"],
        path: "Tests/GlideUITests"
    ),
]
#endif
