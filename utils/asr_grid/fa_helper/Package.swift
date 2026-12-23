// swift-tools-version: 6.2
// A long-lived FluidAudio process for grid.py's `fluidaudio` runtime: Core ML models
// FluidAudio runs that have no Python or MLX route (Nemotron Unified), plus FluidAudio's
// own Parakeet v3 so a timing race runs both in one process, and Cohere Transcribe 2
// Nano's Core ML port. See main.swift.
import PackageDescription

let package = Package(
    name: "fa-helper",
    platforms: [.macOS(.v14)],
    dependencies: [
        // 7e73ea3 (0.18.8, 20 Dec 2026): Nemotron Unified on the Unified managers (#1071) and
        // Cohere Transcribe 2 Nano (`CohereAsrConfig.Model.transcribe2Nano`, #1234), whose v5
        // decoder it loads when the folder has it (#1262). Results before 23 Dec 2026 ran 21da845.
        // No traits: ASR only (drops TTS, diarization and the text-normalisation binary).
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            revision: "7e73ea3099706a21cf06e478c4440d1e9cdd0830",
            traits: []
        )
    ],
    targets: [
        .executableTarget(
            name: "fa-helper",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            path: "Sources"
        )
    ]
)
