#!/bin/bash
set -euo pipefail
# Release, install and iOS builds stay in the main checkout (scripts/slot_run.py).
"$(dirname "$0")/slot_run.sh" --require-main "$0" || exit
exec "$(dirname "$0")/build_core_library.sh" "$@"
