# Testing Wimm

Write tests in the editing session. Run them in the separate session
specified in [AGENTS.md](../../AGENTS.md).
Run the smallest checks covering the change. Stop on failure, report it
to the editor and rerun after the fix. Never edit code in the test session.

## Isolate test data

Use `StoragePaths` for all library paths. XCTest and `WIMM_TEST_MODE` give
each process temporary storage unless `WIMM_BASE_DIR` is set. Unset any
real-library override or point it at disposable storage before running tests.
Use invented names and text. Keep real read-tool evaluations separate.

## Choose checks before editing

| Change | Check |
| --- | --- |
| Core | `scripts/test_wimm_fast.sh` runs `WimmCoreTests` in the root build (`WIMM_TEST_SCOPE=core`) with disposable storage. It builds the Rust core first: without `WIMM_TEST_SEARCH_DYLIB` the tests over it are skipped. |
| Web | `npm test` in `Apps/WimmStudioWeb` |
| Алёна or MCP read tools | Run `wimm-cli eval tools` before and immediately after. Inspect `wimm-cli eval compare <before> <after>`. |
| Capture, Herdr | Check the timings in [audio](AGENTS-AUDIO.MD) or [actions](AGENTS-ACTIONS.MD). |
| Release | `scripts/release_gate.sh` runs Swift tests, release builds including unsigned generic iOS, then web and script tests. |

[ToolEval](../Tool_Eval.md) reads live data without calling a model. Keep
`AgentState/ToolEval/cases.jsonl` private. An answer eval with a model costs money.
See `.github/workflows/ci.yml` for CI, including the disposable secretary CLI smoke test.

## Swift and iOS

Studio, CLI and root tests share `.build`. Run one heavy command per checkout.
No edits, merges or branch switches while it runs, even in other sessions.
Wait for exit, polling every 20–30 seconds.
For direct commands source `scripts/build_budget.sh` and use
`wimm_swift` / `wimm_xcodebuild` (`WIMM_BUILD_JOBS`, three jobs and threads by
default). Preserve the primary `.build` and SwiftPM cache. See
[build budget](../Local_Build_Budget.md).

### Build slots

A worktree other than the main checkout keeps no build output (user's
decision 2026-12-18). Its tests and debug builds run in a build slot
(`~/Projects/wimm-core-slots/N`, `WIMM_SLOTS`, default 2) on a snapshot of
its working copy. The test scripts, `wimm_swift` and `wimm_xcodebuild` move
there by themselves. Run any other command as `scripts/slot_run.sh <command>`;
`--status` shows who holds which slot. `WIMM_SLOT_MODE=off` runs a debug
build or test in place.

- Never edit, commit or keep work in a slot. Each run resets its tracked and
  unignored files; ignored ones such as `node_modules` stay. Files a command
  changes there come back only as the patch it lists.
- Each run copies the main checkout's git-ignored `AppBundle/` into the slot
  (the debug `wimm-studio` links its `DevInfo.plist`). A new ignored file a
  build needs goes into `LOCAL_DIRS` in `scripts/slot_run.py`, never one with
  keys.
- Never run `swift build` or `cargo build` raw in a worktree.
- Start a new script that builds with the slot line of
  `scripts/test_wimm_fast.sh`, or the `--require-main` line of
  `scripts/make_cli.sh` for release and install scripts.

- Find the physical iPhone with `xcrun devicectl list devices` and pass
  `-destination 'platform=iOS,id=<udid>'`. Report an unavailable phone.
  Do not silently substitute a simulator or use the desktop Simulator tool.
- When a simulator is necessary, target the existing **Wimm Test iPhone**
  by its exact UDID from the user's instructions. Avoid the first-available
  default in `scripts/run_ios.sh`. Only create or use a different simulator
  on explicit request. Keep test-host signing enabled for CloudKit.
  `CODE_SIGNING_ALLOWED=NO` causes the test host to trap.
  `scripts/check_ios_build.sh` only compiles for a generic simulator. Every
  simulator build needs the [Rust target for it](AGENTS-BUILD.MD#ios).

## Diagnose

Under `$HOME/Library/Application Support/Wimm/` look in `Recordings/` for
originals and sidecars, `logs/events/` for Mac events and
`logs/devices/<model>-<id>/` for iPhone logs. Plain `log()` goes to stderr
and unified logging (`app.wimm` / `core`). `DeviceLogSync` uploads three days
of compressed logs outside private mode. Keep its `wimm-logs-*` records free
of `updatedAt` so note sync ignores them.
