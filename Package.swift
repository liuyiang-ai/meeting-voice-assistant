// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MeetingVoiceAssistant",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "MeetingCore", targets: ["MeetingCore"]),
        .executable(name: "MeetingVoiceAssistant", targets: ["MeetingVoiceAssistant"]),
    ],
    targets: [
        .target(name: "MeetingCore"),
        .target(name: "MeetingCapture"),
        .executableTarget(
            name: "MeetingVoiceAssistant",
            dependencies: ["MeetingCore", "MeetingCapture"]
        ),
        .testTarget(
            name: "MeetingCoreTests",
            dependencies: ["MeetingCore"]
        ),
        .testTarget(
            name: "MeetingCaptureTests",
            dependencies: ["MeetingCapture"]
        ),
        .testTarget(
            name: "MeetingVoiceAssistantTests",
            dependencies: ["MeetingVoiceAssistant"]
        ),
    ]
)
