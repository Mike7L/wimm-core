#!/bin/bash
# Mirror Wimm Studio sidecars and text notes (without audio/images/PDFs) plus
# an optional personal Markdown document to an always-online Windows machine
# over Tailscale.
#
# Environment:
#   WIMM_LIBRARY    Source library (default: ~/Library/Application Support/Wimm)
#   WIMM_DOCUMENT   Optional personal Markdown document (e.g. me_structured.md)
#   WIMM_SYNC_DEST  Required destination over Tailscale:
#                     - rclone:<remote>:<path>  (e.g. rclone:win-sftp:/D:/WimmData)
#                     - /Volumes/...            (mounted Windows SMB share)
#                     - user@host:/path         (rsync over SSH / Tailscale)
#
# Usage: scripts/sync_mirror.sh [--dry-run]
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

dry_run=0
while (( $# )); do
    case "$1" in
        --dry-run) dry_run=1 ;;
        -h|--help)
            sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "sync_mirror.sh: unknown option: $1" >&2
            exit 2
            ;;
    esac
    shift
done

library="${WIMM_LIBRARY:-$HOME/Library/Application Support/Wimm}"
src_recordings="$library/Recordings"
document="${WIMM_DOCUMENT:-}"
dest="${WIMM_SYNC_DEST:-}"

if [[ ! -d "$src_recordings" ]]; then
    echo "sync_mirror.sh: Recordings directory not found: $src_recordings" >&2
    exit 1
fi
if [[ -z "$dest" ]]; then
    echo "sync_mirror.sh: WIMM_SYNC_DEST is required (rclone:<remote>:<path>, /Volumes/..., or user@host:/path)" >&2
    exit 2
fi
if [[ -n "$document" && ! -f "$document" ]]; then
    echo "sync_mirror.sh: WIMM_DOCUMENT not found: $document" >&2
    exit 1
fi

lock_dir="/tmp/wimm-sync-mirror.lock"
if ! mkdir "$lock_dir" 2>/dev/null; then
    echo "sync_mirror.sh: another sync is already running ($lock_dir)" >&2
    exit 0
fi
trap 'rmdir "$lock_dir" 2>/dev/null || true' EXIT

if [[ "$dest" == rclone:* ]]; then
    remote_base="${dest#rclone:}"
    remote_base="${remote_base%/}"
    rclone_args=(
        sync "$src_recordings" "$remote_base/Recordings"
        --transfers 16
        --checkers 32
        --filter "- .*"
        --filter "+ *.meta.json"
        --filter "+ *.metadata.json"
        --filter "+ *.md"
        --filter "+ *.txt"
        --filter "+ *.markdown"
        --filter "- *"
    )
    (( dry_run )) && rclone_args+=(--dry-run)
    rclone "${rclone_args[@]}"

    if [[ -n "$document" ]]; then
        doc_args=(copyto "$document" "$remote_base/$(basename "$document")")
        (( dry_run )) && doc_args+=(--dry-run)
        rclone "${doc_args[@]}"
    fi
elif [[ "$dest" == /* ]]; then
    dest="${dest%/}"
    if [[ ! -d "$dest" ]]; then
        echo "sync_mirror.sh: mounted destination does not exist: $dest" >&2
        exit 1
    fi
    (( dry_run )) || mkdir -p "$dest/Recordings"
    rsync_args=(
        -rt --delete-delay --inplace
        --exclude='.*'
        --include='*.meta.json'
        --include='*.metadata.json'
        --include='*.md'
        --include='*.txt'
        --include='*.markdown'
        --exclude='*'
    )
    (( dry_run )) && rsync_args+=(--dry-run)
    rsync "${rsync_args[@]}" "$src_recordings/" "$dest/Recordings/"

    if [[ -n "$document" ]]; then
        doc_args=(-t)
        (( dry_run )) && doc_args+=(--dry-run)
        rsync "${doc_args[@]}" "$document" "$dest/$(basename "$document")"
    fi
else
    dest="${dest%/}"
    rsync_args=(
        -az --delete-delay
        --exclude='.*'
        --include='*.meta.json'
        --include='*.metadata.json'
        --include='*.md'
        --include='*.txt'
        --include='*.markdown'
        --exclude='*'
    )
    (( dry_run )) && rsync_args+=(--dry-run)
    rsync "${rsync_args[@]}" "$src_recordings/" "$dest/Recordings/"

    if [[ -n "$document" ]]; then
        doc_args=(-az)
        (( dry_run )) && doc_args+=(--dry-run)
        rsync "${doc_args[@]}" "$document" "$dest/$(basename "$document")"
    fi
fi
