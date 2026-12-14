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
        // 21da845 (9 Dec 2026): Nemotron Unified on the Unified managers (#1071) and
        // Cohere Transcribe 2 Nano (`CohereAsrConfig.Model.transcribe2Nano`, #1234) with
        // the x*x re-exports (#1243) and the flat-footprint fix for repeated calls (#1247).
        // No traits: ASR only (drops TTS, diarization and the text-normalisation binary).
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            revision: "21da845be254c736aa7f02e68e0b5e129f8deb6f",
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
