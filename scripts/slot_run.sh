#!/usr/bin/env bash
# Build slots: a build or test command of a worktree runs in a warm, fixed checkout.
# Usage and reasons: scripts/slot_run.py (scripts/slot_run.sh --help).
exec python3 "$(dirname "${BASH_SOURCE[0]}")/slot_run.py" "$@"
