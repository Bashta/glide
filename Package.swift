// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Freefall",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Freefall", targets: ["Freefall"]),
    ],
    targets: [
        // Pure logic: action language, Claude stream protocol, prompt, agent loop. No AppKit.
        .target(
            name: "FreefallCore",
            path: "Sources/FreefallCore"
        ),
        // The macOS app: perception (AX + ScreenCaptureKit), actuation (CGEvent), overlay, panel, voice.
        .executableTarget(
            name: "Freefall",
            dependencies: ["FreefallCore"],
            path: "Sources/Freefall",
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
            name: "FreefallCoreTests",
            dependencies: ["FreefallCore"],
            path: "Tests/FreefallCoreTests",
            exclude: ["Fixtures"]
        ),
        // Pure command-bar logic in the app target (anchors, surfaces, timing).
        .testTarget(
            name: "FreefallUITests",
            dependencies: ["Freefall"],
            path: "Tests/FreefallUITests"
        ),
    ]
)
