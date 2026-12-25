# Wimm

Voice-first personal notes for macOS and iOS: capture by voice or file, keep a
durable note with its media, transcribe on-device (Parakeet) or in the cloud,
and recall the literal text with citations. An LLM "secretary" folds new notes
into one long, sourced Markdown document that the user corrects by voice.

This repository holds the current apps only:

| Part | Path | What it is |
|---|---|---|
| Studio (macOS) | `Apps/WimmStudio` | SwiftUI app: capture HUD, document, inbox, voice assistant |
| Studio web view | `Apps/WimmStudioWeb` | Vite/React UI served by Studio (feed, inbox) |
| iOS app | `Sources/WimmiOS`, `Sources/WimmShareExtension` | Recorder, notes, share extension (XcodeGen: `project.yml`) |
| CLI | `Sources/WimmCLI` | `wimm-cli`: library tools and the secretary's commands; `wimm-cli mcp` becomes the Rust MCP server |
| Core | `Packages/WimmCore` | `WimmDomain`, `WimmInfrastructure`, `WimmSecretary` |
| Shared | `Sources/WimmTranscription`, `Sources/WimmDocumentUI` | Transcription routing, shared document UI |
| Rust workspace | [Rust/](Rust/README.md) | The core that Studio, the iPhone and `wimm-cli` call, Studio's worker, Rust CLI/MCP and HUD |

## Build

Studio builds its Rust components with Cargo from the included workspace.
Install the Rust toolchain with rustup. Notes, the document, the secretary and
Alyona go only through the Rust core, so Studio is not packaged without it. The worker for delegated
tasks can be left out with `WIMM_STUDIO_RUST_WORKER=0`.

```bash
scripts/make_studio.sh -i      # Studio app (needs a signing identity, or ALLOW_ADHOC=1)
scripts/make_cli.sh -i         # wimm-cli
xcodegen && open Wimm.xcodeproj  # iOS app
```

Tests: `swift test` (core only: `scripts/test_wimm_fast.sh`). Tests never touch
a real library: under `WIMM_TEST_MODE` storage resolves to a per-process temp
directory.

Swift 6 / SwiftUI, Swift Package Manager, macOS 14+, iOS 17+.

## License

Apache License 2.0 — see [LICENSE](LICENSE) and [NOTICE](NOTICE).
