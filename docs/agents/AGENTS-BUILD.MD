# Integration and delivery

Follow the session split in [AGENTS.md](../../AGENTS.md). Run only the
operations the task calls for. Follow [testing](AGENTS-TESTING.MD) for checks,
the shared build budget and device selection. Before a release run
`scripts/release_gate.sh`. Never continue to delivery after a failed check.
Release builds, archives, installs and iOS scripts run only in the main
checkout and refuse in worktrees and [build slots](AGENTS-TESTING.MD#build-slots)
(`WIMM_RELEASE_HERE=1` overrides). Integrate a worktree's branch first.

## Update Studio

1. Inspect the branch and worktree. Integrate only ready work. A dirty file
   alone says nothing about readiness. Resolve conflicts in the editing session.
   Finish edits, branch switches and integration before building. Keep unrelated
   cleanup, optimization and investigation out of the update.
2. Run the smallest relevant checks once. Reuse valid results for unchanged
   code. Stop on failure. Finish any requested commits before the install build.
3. Run `scripts/make_studio.sh -i`. Also run `scripts/make_cli.sh -i` if
   commands Studio uses or their dependencies changed.
4. Verify Studio is installed and launchable. Keep an unchanged process running.
   Preserve any active recording across a required restart. Report what was
   updated and which checks passed.

## iOS

- Generate `Wimm.xcodeproj` with `xcodegen` from `project.yml`. Keep the
  generated project out of commits. Put iOS-only shared resources and
  `L10n.swift` in `Sources/WimmiOSShared` and list them in `project.yml`.
- A build for a physical iPhone first builds the Rust core
  (`scripts/build_ios_core.sh`, the target `WimmRustCore` in `project.yml`).
  The app and its notification and share extensions link it and depend on it.
  It needs `rustup target add aarch64-apple-ios` once. A simulator build skips
  it: Алёна there cannot read notes, only the document, shared files wait
  in `ShareInbox/`, and an edited note, a written text or an import is not saved.
- For an app update, archive Release, upload to App Store Connect and
  distribute through TestFlight. Device testing is separate from delivery.
