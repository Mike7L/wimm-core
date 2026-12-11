#!/usr/bin/env python3
"""Backfill top-level `fileExtension` into existing Wimm sidecars.

Dry-run by default; pass `--apply` to update `.meta.json` / `.metadata.json`
files in place (preserving file mode and mtime).
"""
import argparse
import json
import os
from pathlib import Path
import re
import tempfile

AUDIO_EXTENSIONS = {
    "m4a", "mp3", "wav", "aiff", "aif", "caf", "flac", "aac", "opus", "oga", "ogg",
}
PREVIEW_IMAGE_EXTENSIONS = {"heic", "png", "jpg", "jpeg"}
SCREEN_SUFFIX_RE = re.compile(r"^(.*)_screen\d+$")


def strip_derived_audio_suffix(base: str) -> str:
    while True:
        if base.endswith("_mini"):
            base = base[:-5]
        elif base.endswith("_micro"):
            base = base[:-6]
        else:
            return base


def preview_image_session_base(stem: str, ext: str) -> str | None:
    if ext not in PREVIEW_IMAGE_EXTENSIONS:
        return None
    match = SCREEN_SUFFIX_RE.match(stem)
    return match.group(1) if match else stem


def sidecar_base(name: str) -> str | None:
    if name.endswith(".meta.json"):
        return name[:-10]
    if name.endswith(".metadata.json"):
        return name[:-14]
    return None


def write_atomic_preserving_times(path: Path, data: bytes) -> None:
    info = path.stat()
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=f".{path.name}.tmp-", delete=False) as handle:
        temporary = Path(handle.name)
        try:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
            os.chmod(temporary, info.st_mode & 0o777)
            os.utime(temporary, ns=(info.st_atime_ns, info.st_mtime_ns))
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def scan_library(library: Path):
    recordings = library / "Recordings"
    if not recordings.is_dir():
        raise FileNotFoundError(f"Recordings directory not found: {recordings}")

    candidates: list[tuple[str, str]] = []
    sidecars: list[tuple[str, Path]] = []

    for entry in sorted(recordings.iterdir(), key=lambda p: p.name):
        name = entry.name
        if name.startswith(".") or not entry.is_file():
            continue
        base = sidecar_base(name)
        if base is not None:
            sidecars.append((base, entry))
            continue
        stem, dot, raw_ext = name.rpartition(".")
        if not dot:
            continue
        ext = raw_ext.lower()
        if not ext or ext == "json":
            continue
        candidates.append((stem, ext))

    def is_derived_audio(stem: str, ext: str) -> bool:
        return ext in AUDIO_EXTENSIONS and strip_derived_audio_suffix(stem) != stem

    primary_bases = {
        stem
        for stem, ext in candidates
        if not is_derived_audio(stem, ext) and preview_image_session_base(stem, ext) is None
    }

    stem_exts: dict[str, set[str]] = {}
    for stem, ext in candidates:
        if is_derived_audio(stem, ext) and strip_derived_audio_suffix(stem) in primary_bases:
            continue
        session = preview_image_session_base(stem, ext)
        if session is not None and session in primary_bases:
            continue
        stem_exts.setdefault(stem, set()).add(ext)

    stats = {
        "total_sidecars": len(sidecars),
        "already_set": 0,
        "to_update": 0,
        "no_primary": 0,
        "ambiguous": 0,
        "invalid_json": 0,
    }
    updates: list[tuple[Path, bytes]] = []

    for base, path in sidecars:
        try:
            raw = path.read_bytes()
            data = json.loads(raw)
        except Exception:
            stats["invalid_json"] += 1
            continue
        if not isinstance(data, dict):
            stats["invalid_json"] += 1
            continue

        existing = data.get("fileExtension")
        if isinstance(existing, str) and existing.strip():
            stats["already_set"] += 1
            continue

        exts = stem_exts.get(base)
        if not exts:
            stats["no_primary"] += 1
            continue
        if len(exts) > 1:
            stats["ambiguous"] += 1
            continue

        ext = next(iter(exts))
        data["fileExtension"] = ext
        payload = (json.dumps(data, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode("utf-8")
        updates.append((path, payload))
        stats["to_update"] += 1

    return stats, updates


def main() -> int:
    default_lib = os.environ.get("WIMM_BASE_DIR") or str(Path.home() / "Library/Application Support/Wimm")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--library", type=Path, default=Path(default_lib), help="Wimm library directory")
    parser.add_argument("--apply", action="store_true", help="Write changes to sidecar files")
    args = parser.parse_args()

    stats, updates = scan_library(args.library.expanduser())
    mode = "APPLY" if args.apply else "DRY-RUN"
    print(f"[{mode}] library: {args.library.expanduser()}")
    for key in ("total_sidecars", "already_set", "to_update", "no_primary", "ambiguous", "invalid_json"):
        print(f"  {key}: {stats[key]}")

    if not args.apply:
        if updates:
            print("Pass --apply to write these updates.")
        return 0

    for path, payload in updates:
        write_atomic_preserving_times(path, payload)
    print(f"Updated {len(updates)} sidecar(s).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
