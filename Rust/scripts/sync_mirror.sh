#!/bin/bash
# Mirror Wimm Studio sidecars and text notes (without audio/images/PDFs) plus
# an optional personal Markdown document to an always-online Windows machine
# over Tailscale.
#
# Wimm Studio now runs the rclone delivery itself (`wimm-worker mirror`,
# Rust/docs/windows-mirror.md step 5); this script stays for manual runs,
# --dry-run and the rsync destinations.
#
# Environment:
#   WIMM_LIBRARY    Source library (default: ~/Library/Application Support/Wimm)
#   WIMM_PULL_BIN  Optional absolute path to wimm for pulling Outbox before rclone sync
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

dest_hash="$(printf '%s' "$dest" | shasum -a 256 | cut -c1-12)"
lock_dir="/tmp/wimm-sync-mirror-${dest_hash}.lock"
release_lock() {
    if [[ -n "${pid_lock:-}" ]]; then
        rm -f -- "$pid_lock"
    else
        rmdir "$lock_dir" 2>/dev/null || true
    fi
}
if [[ -x /usr/bin/shlock ]]; then
    # macOS shlock recovers a dead owner's lock after a killed launchd job.
    pid_lock="${TMPDIR:-/tmp}/wimm-sync-mirror-${dest_hash}.pid"
    /usr/bin/shlock -f "$pid_lock" -p "$$" || exit 0
elif ! mkdir "$lock_dir" 2>/dev/null; then
    echo "sync_mirror.sh: another sync is already running ($lock_dir)" >&2
    exit 0
fi
trap release_lock EXIT

if [[ "$dest" == rclone:* ]]; then
    remote_base="${dest#rclone:}"
    remote_base="${remote_base%/}"
    pull_bin="${WIMM_PULL_BIN:-}"
    batch=""
    pull_failed=0
    trash_failed=0
    if [[ -n "$pull_bin" && "$dry_run" == 0 ]]; then
        # A fresh snapshot keeps late arrivals and incomplete transfers out of the ACK list.
        umask 077
        batch="$(mktemp -d "${TMPDIR:-/tmp}/wimm-pull.XXXXXXXX")"
        trap 'rm -rf -- "$batch"; release_lock' EXIT
        # Messages first, audio second: a message is written after its audio is
        # whole, so every message in the batch has complete audio beside it.
        if rclone copy "$remote_base/Outbox" "$batch" --max-depth 1 --include '*.json' --max-size 6100000 \
            && rclone copy "$remote_base/Outbox" "$batch" --max-depth 1 --include '*.opus' --max-size 2G; then
            if ! "$pull_bin" --library "$library" notes import-outbox --dir "$batch" > "$batch/ack"; then
                pull_failed=1
            fi
        else
            pull_failed=1
            echo "Outbox pull failed, retrying next cycle" >&2
        fi
        # Trash requests and cancels made on the mirror: queued here for Studio,
        # which alone moves notes (wimm_core::trash). A missing folder lists
        # nothing; a failure here never holds back the note Outbox above.
        mkdir -p "$batch/trash"
        trash_list="$(rclone lsf "$remote_base/Outbox/trash" --max-depth 1 \
            --include '*.request' --include '*.cancel' 2>/dev/null || true)"
        if [[ -n "$trash_list" ]]; then
            if rclone copy "$remote_base/Outbox/trash" "$batch/trash" --max-depth 1 \
                --include '*.request' --include '*.cancel' --max-size 1000000; then
                if ! "$pull_bin" --library "$library" notes import-trash-requests --dir "$batch/trash" > "$batch/trash-ack"; then
                    trash_failed=1
                fi
            else
                trash_failed=1
                echo "Trash request pull failed, retrying next cycle" >&2
            fi
        fi
    fi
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
    # Keep pending notes searchable until the mirror has caught up.
    if [[ "$pull_failed" == 0 && -n "$batch" && -s "$batch/ack" ]]; then
        rclone move "$remote_base/Outbox" "$remote_base/Sent" --files-from-raw "$batch/ack" --no-traverse --immutable
    fi
    if [[ -n "$batch" && -s "$batch/trash-ack" ]]; then
        rclone move "$remote_base/Outbox/trash" "$remote_base/Sent/trash" --files-from-raw "$batch/trash-ack" --no-traverse --immutable
    fi
    # Studio's answers go back, so `wimm notes trash --pending` on the mirror shows them.
    if [[ -d "$library/Requests/trash" ]]; then
        receipt_args=(copy "$library/Requests/trash" "$remote_base/Receipts/trash" --max-depth 1 --include '*.receipt.json')
        (( dry_run )) && receipt_args+=(--dry-run)
        rclone "${receipt_args[@]}"
    fi

    if [[ -n "$document" ]]; then
        doc_args=(copyto "$document" "$remote_base/$(basename "$document")")
        (( dry_run )) && doc_args+=(--dry-run)
        rclone "${doc_args[@]}"
    fi
    exit $(( pull_failed || trash_failed ))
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
