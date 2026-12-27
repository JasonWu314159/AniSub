// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AniSub",
    defaultLocalization: "zh-Hant",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "AniSub", targets: ["AniSub"])
    ],
    targets: [
        .executableTarget(
            name: "AniSub",
            path: "Sources/AniSub",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("WebKit"),
                .linkedFramework("Speech"),
                .linkedFramework("Translation"),
                .linkedFramework("NaturalLanguage"),
                .linkedFramework("Security")
            ]
        )
    ]
)
