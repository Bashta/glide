// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Glide",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Glide", targets: ["Glide"]),
    ],
    targets: [
        // Pure logic: action language, Claude stream protocol, prompt, agent loop. No AppKit.
        .target(
            name: "GlideCore",
            path: "Sources/GlideCore"
        ),
        // The macOS app: perception (AX + ScreenCaptureKit), actuation (CGEvent), overlay, panel, voice.
        .executableTarget(
            name: "Glide",
            dependencies: ["GlideCore"],
            path: "Sources/Glide",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Speech"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreImage"),
            ]
        ),
        .testTarget(
            name: "GlideCoreTests",
            dependencies: ["GlideCore"],
            path: "Tests/GlideCoreTests",
            exclude: ["Fixtures"]
        ),
        // Pure command-bar logic in the app target (anchors, surfaces, timing).
        .testTarget(
            name: "GlideUITests",
            dependencies: ["Glide"],
            path: "Tests/GlideUITests"
        ),
    ]
)
