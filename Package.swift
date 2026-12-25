// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AIFirstEditor",
    platforms: [.macOS(.v26)],
    targets: [
        // Pure value types and edit operations. No Apple media frameworks, so it is fast to test.
        .target(name: "EditorCore"),
        // AVFoundation / Core Image / Metal: playback, compositing, export, transcription.
        .target(name: "EditorEngine", dependencies: ["EditorCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // Editing tools exposed to models, the local MCP server, and the AI providers.
        .target(name: "EditorAI", dependencies: ["EditorCore"]),
        .executableTarget(
            name: "AIFirstEditor",
            dependencies: ["EditorCore", "EditorEngine", "EditorAI"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "EditorCoreTests", dependencies: ["EditorCore"]),
        .testTarget(name: "EditorEngineTests", dependencies: ["EditorEngine", "EditorAI"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "EditorAITests", dependencies: ["EditorAI"]),
        .testTarget(name: "AppTests", dependencies: ["AIFirstEditor"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
