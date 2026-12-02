# Parakeet warm-up at Studio launch (2026-12-01)

Studio preloads Parakeet at launch (`ParakeetTranscriptionAdapter.preload`) so live
text and file runs do not pay for the model load. The event log line
`[Capture] Parakeet preload finished in N s` showed 35–140 s on most launches and
0.9–3.6 s on a few.

## Cause

- The slow launches are a full Core ML / Neural Engine compile of the encoder
  (`Encoder.mlmodelc`, 594 MB weights). Unified log of one launch (preload
  114 s): in-process MIL work 31 s, then `ANECompilerService` "compilation of
  network" 71 s. The preload did not wait for the local-inference queue.
- The fast launches are cache hits: `ANECompilerService` does not run.
- The OS keeps compiled programs per executable (path and code signature).
  Standalone test tool, same model: first run 44.0 s, same binary again 0.6 s,
  `touch` 0.5 s, identical copy at a new path 43.4 s, rebuilt binary at the
  same path 44.5 s. So the first launch after every `make_studio.sh` build
  compiles from scratch; later launches of that build take about a second.
  This cannot be avoided from inside the app.
- The compile was slow because the load ran on the utility-QoS inference
  executor and `ANECompilerService` works at the QoS of the request. Cold
  compile of the encoder, same Mac and conditions (battery, display off):
  utility 879 s, user-initiated 52 s. With display on: default QoS 43 s
  (12 s in-process + 30 s ANE).

## Decision

The load stays at utility QoS (user's decision 2026-12-01): the main thread and
recording matter more than a faster compile. A user-initiated load was tried and
reverted. So the first launch after a build keeps paying the cold compile at
utility (about 1–2 min plugged in and in use, much longer on battery with the
display off); every other launch takes about a second.

## Solution (2026-12-02): standalone `WimmParakeet` helper + direct local load

Because macOS keys compiled ANE programs on the calling executable's path and
code signature, keeping Parakeet inside a dedicated, rarely-rebuilt helper
executable (`~/.local/share/wimm/WimmParakeet`) avoids recompilation across
Studio and CLI updates:

- `WimmParakeet` (`Sources/WimmParakeet`) links only `WimmParakeetRuntime` and
  `FluidAudio` — none of `WimmStudio`, `WimmDocumentUI`, `WimmSecretary`,
  `WimmDomain` or `WimmInfrastructure`.
- `scripts/make_parakeet.sh` (invoked by `scripts/make_studio.sh` and
  `scripts/make_cli.sh`) checks a content receipt (`.build/parakeet-update-receipt.json`)
  keyed only on `WimmParakeet`, `WimmParakeetRuntime`, the `FluidAudio` pin in
  `Package.resolved`, and signing identity. When unchanged, it skips both build
  and `codesign` in ~0.3 s, leaving the installed binary and its OS ANE cache
  untouched. On first install or update, it runs `WimmParakeet --warm ultra`
  once at default QoS so even the first Studio launch hits the warm cache.
- `ParakeetWorkerClient` (`WimmInfrastructure`, macOS only) spawns
  `WimmParakeet serve` over length-prefixed stdin/stdout pipes (raw Float32
  samples for live preview, file paths for file runs), keeps preload at utility
  QoS and live reads at default QoS, restarts on unexpected exit, releases
  100% of helper memory on `unload`, and falls back to in-process
  `ParakeetManagerCache` on iOS or when the helper is absent or disabled
  (`WIMM_PARAKEET_IN_PROCESS=1`).
- `ParakeetModelLoader` uses `AsrModels.loadLocal` directly when model files
  are already on disk (skipping four redundant `ModelHub` manifest checks and
  the multifunction encoder-ladder probe), falling back to `AsrModels.load` for
  downloads and corruption recovery.

### Measurements (M1, 8 GB, macOS 26.5.1, battery power)

- GPU encoder alternative (`.cpuAndGPU`) was ruled out on M1: cold load 45.4 s
  (+ 7.5 s first predict), warm load still 13.2 s (+ 7.5 s first predict), and
  15 s encoder inference 1.28 s vs 0.043 s on ANE.
- `WimmParakeet --warm ultra`: cold prime 45.6 s once at install, warm reload
  **0.47 s** (default QoS).
- `scripts/make_parakeet.sh` on unchanged helper: **0.33 s** no-op.
- Freshly rebuilt & re-signed `wimm-cli profile-models --fresh` (first run
  after rebuild, utility QoS on battery): **1.4–2.4 s** (real audio live reads
  0.07–0.13 s), down from 45–140 s plugged in (400–879 s on battery).
- In-process `ParakeetTranscriptionAdapter.preload` logs
  `[Parakeet] ultra loaded via helper in …` when served by the helper.
- Caveat: macOS `CacheDelete` purges `~/Library/Caches/*/com.apple.e5rt.e5bundlecache/`
  when the system disk runs near 99–100% full, which forces a one-time cold
  recompile on the next load regardless of binary stability.
