# Tera TTS warm-up, latency and memory (2026-12-02)

TeraTTSv2 (`ru_f2` / `ru_f1` / `ru_m1` / `ru_m5`, Core ML + SQLite accentor)
showed ~32 s cold start after Studio/CLI rebuilds, ~6 s per chunk in Studio Web
read-aloud (`wimm-cli speak --engine tera`), and a ~2.4–3.1 GB RAM spike on the
first utterance.

## Cause

1. **`nn_omograph_int8` under `computeUnits = .all` ran on GPU (MPSGraph):**
   - `nn_omograph_int8` (86 MB RoBERTa homograph disambiguator) was loaded with
     `.all`, which routed it to GPU/MPSGraph.
   - Its first `prediction` in every process compiled Metal shaders for
     4.4–6.4 s and expanded physical memory to **~3.1 GB** (the rest of Tera
     uses < 60 MB).
   - Separate per-device measurements of `nn_omograph_int8` on M1:
     - `.all` (GPU): ~3,120 MB RAM, 4.4–6.4 s first predict (then 7–8 ms)
     - `.cpuAndNeuralEngine`: ~283 MB RAM, 7.5–10 s cold compile, 15 ms first / 3 ms next
     - `.cpuOnly`: **~22 MB RAM**, ~0.9–1.4 s cold load (0.02 s warm), ~10–30 ms predict
2. **Per-executable macOS ANE cache invalidation:**
   - Like Parakeet (`docs/Parakeet_Warmup.md`), `ANECompilerService` keys
     compiled Neural Engine programs (`com.apple.e5rt.e5bundlecache`) on the
     calling executable's path and code signature. Rebuilding `WimmStudio` or
     `WimmCLI` invalidated the cache and forced a full cold compile.
3. **Eager sequential load + per-chunk CLI spawns:**
   - All 6 Core ML models loaded sequentially at utility QoS on startup, even
     for interactive CLI runs.
   - `TeraSpeech.prepare()` ran a throwaway `"Да, дома."` warm-up synthesis on
     every one-shot `wimm-cli speak` call.
   - Studio Web (`Apps/WimmStudioWeb/server/shouldersApi.ts`) spawned a new
     `WimmCLI speak` subprocess per chunk (and preferred `.build/debug/WimmCLI`
     first), reloading all models and re-parsing the 2.7 MB BPE tokenizer on
     every chunk.

## Solution

1. **Compute units and lazy accentor (`WimmTeraRuntime`):**
   - The 4 core TTS models (`duration_predictor`, `text_encoder`,
     `sampler_step_int8`, `vocoder`) load in parallel on `.cpuAndNeuralEngine`.
   - Both Russian stress models (`nn_omograph_int8` and 2.1 MB FP32
     `nn_accent`) run on `.cpuOnly` and load lazily on the first homograph or
     OOV word; `ruaccent.sqlite` (3.19M unambiguous forms) opens immediately.
   - `TeraSpeech` registers with `LocalModelResources` on both helper and
     in-process paths (reloading transparently after memory-pressure eviction).
2. **Standalone `WimmTera` helper (`Sources/WimmTera`):**
   - Links only `WimmTeraRuntime` (Apple Foundation, CoreML, SQLite3, Darwin —
     zero third-party, FluidAudio, or app dependencies), installed at
     `~/.local/share/wimm/WimmTera`.
   - `scripts/make_tera.sh` (invoked by `scripts/make_studio.sh` and
     `scripts/make_cli.sh`) checks `.build/tera-update-receipt.json` via
     `scripts/app_update_cache.py --kind tera`, skipping build and `codesign`
     in ~0.25 s when unchanged so the OS ANE cache stays intact across Studio,
     CLI and Parakeet updates. On install/update it runs `WimmTera --warm` once
     at default QoS.
   - `TeraWorkerClient` (`WimmInfrastructure`, macOS only) communicates with
     `WimmTera serve` over length-prefixed stdin/stdout pipes (JSON headers +
     raw Float32 PCM payload, or atomic WAV write when `outPath` is supplied),
     restarts once on unexpected exit, terminates the helper on unload to
     return 100% of memory, and falls back to in-process `TeraCoreEngine` on
     iOS, in tests, or when `WIMM_TERA_IN_PROCESS=1`.
3. **Studio Web persistent worker + CLI interactive path:**
   - `Apps/WimmStudioWeb/server/teraWorker.ts` keeps one `WimmTera serve`
     process alive across read-aloud chunks, writes WAVs directly to the cache
     path, and shuts the helper down after 120 s of idle time (0 MB held when
     idle), falling back to `WimmCLI speak` if `WimmTera` is absent.
   - `resolveWimmCliBinary()` prefers `~/.local/bin/wimm-cli` and release
     builds over `.build/debug/WimmCLI`.
   - `wimm-cli speak --engine tera` calls
     `TeraSpeech.shared.prepare(interactive: true, warmUp: false)`.

## Measurements (MacBook Air M1, 8 GB, macOS 26.5.1, `ru_f2`)

- `scripts/make_tera.sh` one-time cold prime (`WimmTera --warm`, all 6 models +
  synthesis): **19.7 s** (`tts4` 17.9 s, `accentor` 1.71 s, `synth` 0.08 s).
- `scripts/make_tera.sh` on unchanged helper: **0.25 s** no-op.
- Warm `WimmTera --warm` (fresh process, all 6 models + synthesis): **0.35 s**
  (`tts4` 0.08 s, `nn_omograph` model 0.02 s + tokenizer 0.13 s, `synth` 0.07 s).
- Studio Web `TeraWorkerClient` over 3 Russian chunks with homographs
  (`дома`, `стоит`, `замок`):
  - Chunk 1 (fresh `WimmTera serve` spawn + 5.15 s audio): **486 ms** wall
    (280 ms synth), `phys_footprint` **56 MB** (RSS 161 MB).
  - Chunk 2 (3.68 s audio): **128 ms** wall (126 ms synth), `phys_footprint` **58 MB**.
  - Chunk 3 (4.00 s audio): **95 ms** wall (94 ms synth), `phys_footprint` **60 MB**.
- Freshly rebuilt `wimm-cli speak --engine tera` (4.14 s audio): **1.14 s**
  total wall time via `WimmTera` helper.
- Caveat: as with `WimmParakeet`, macOS `CacheDelete` can purge
  `~/Library/Caches/WimmTera/com.apple.e5rt.e5bundlecache/` when free disk
  space runs very low, causing a one-time cold recompile of the 4 TTS models on
  the next load (`nn_omograph_int8` and `nn_accent` stay on CPU and are
  unaffected).
