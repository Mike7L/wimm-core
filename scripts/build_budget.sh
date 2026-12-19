#!/usr/bin/env bash
# Source this from local build/test entry points. Keep the laptop usable while
# compiling FluidAudio/WhisperKit, including whole-module Release compilation.
WIMM_BUILD_JOBS="${WIMM_BUILD_JOBS:-3}"
if [[ ! "$WIMM_BUILD_JOBS" =~ ^[1-9][0-9]*$ ]]; then
  echo "WIMM_BUILD_JOBS must be a positive integer" >&2
  return 2
fi

# The checkout this file belongs to (it is sourced from bash and from zsh).
if [ -n "${BASH_VERSION:-}" ]; then
  _wimm_budget_file="${BASH_SOURCE[0]}"
elif [ -n "${ZSH_VERSION:-}" ]; then
  eval '_wimm_budget_file="${(%):-%x}"'
else
  _wimm_budget_file="$0"
fi
# No CDPATH, and nothing a zsh chpwd hook prints may end up in the path.
WIMM_BUDGET_ROOT="$(CDPATH= cd -- "$(dirname -- "$_wimm_budget_file")/.." >/dev/null 2>&1 && pwd -P)"
unset _wimm_budget_file

# Only the main checkout and the build slots hold build output (scripts/slot_run.py).
# 0: build here. 1: this is another worktree, the command belongs in a slot.
_wimm_build_here() {
  [ "${WIMM_SLOT:-}" = "$WIMM_BUDGET_ROOT" ] || "$WIMM_BUDGET_ROOT/scripts/slot_run.sh" --here
}

# 0 when the arguments ask for a release build or an archive.
_wimm_is_release() {
  local previous="" argument
  for argument in "$@"; do
    case "$argument" in
      archive|-exportArchive|-c=release|--configuration=release|--configuration=Release) return 0 ;;
    esac
    case "$previous" in
      -c|--configuration|-configuration)
        case "$argument" in release|Release|RELEASE) return 0 ;; esac ;;
    esac
    previous="$argument"
  done
  return 1
}

# Release builds stay in the main checkout, out of worktrees and slots alike.
_wimm_release_here() {
  local name="$1"
  shift
  ! _wimm_is_release "$@" || "$WIMM_BUDGET_ROOT/scripts/slot_run.sh" --require-main "$name"
}

# Runs `<function> <arguments>` of this file in a build slot.
_wimm_in_slot() {
  WIMM_BUILD_JOBS="$WIMM_BUILD_JOBS" "$WIMM_BUDGET_ROOT/scripts/slot_run.sh" \
    bash -c 'source "$1"; shift; "$@"' wimm-slot "$WIMM_BUDGET_ROOT/scripts/build_budget.sh" "$@"
}

wimm_swift() {
  _wimm_release_here wimm_swift "$@" || return
  if ! _wimm_build_here; then
    _wimm_in_slot wimm_swift "$@" || return
    if [ "${1:-}" = build ]; then
      echo "wimm_swift: built in a build slot; this worktree has no .build. A script that uses the product must run as a whole in the slot: scripts/slot_run.sh <script>." >&2
    fi
    return 0
  fi
  local command="$1"
  shift
  # Let llbuild own build.db. Rewriting its dependency lists invalidates the
  # cache; object files and test sources can both be legitimate dependencies.
  # SwiftPM emits package-trait -D flags by iterating a Set. Random hash seeds
  # can reorder identical traits on replanning and invalidate FluidAudio.
  # Scope deterministic hashing to this build invocation, never the shell or
  # the installed app launched afterwards.
  SWIFT_DETERMINISTIC_HASHING=1 nice -n 10 swift "$command" --jobs "$WIMM_BUILD_JOBS" \
    -Xswiftc -num-threads -Xswiftc "$WIMM_BUILD_JOBS" "$@"
}

wimm_xcodebuild() {
  _wimm_release_here wimm_xcodebuild "$@" || return
  if ! _wimm_build_here; then
    _wimm_in_slot wimm_xcodebuild "$@"
    return
  fi
  # The generated project is ignored, so a slot never gets the caller's: make it here.
  if [ -n "${WIMM_SLOT_CALLER:-}" ] && [ -f "$WIMM_BUDGET_ROOT/project.yml" ] && command -v xcodegen >/dev/null; then
    (cd "$WIMM_BUDGET_ROOT" && xcodegen generate --quiet) || return
  fi
  # Archive recreates its build state; the compiler cache survives it.
  # Real iOS archives: 234 s cold, 17 s warm (see docs/Local_Build_Budget.md).
  nice -n 10 xcodebuild -jobs "$WIMM_BUILD_JOBS" \
    COMPILATION_CACHE_ENABLE_CACHING=YES \
    "OTHER_SWIFT_FLAGS=\$(inherited) -num-threads $WIMM_BUILD_JOBS" "$@"
}
