#!/usr/bin/env python3
"""Rename legacy iPhone recording families in an offline Wimm library."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import tempfile

LEGACY = re.compile(r"^(recording_\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z)(?=[._]|$)")
PATH_KEYS = {"recordingURL", "audioPath", "localRelativePath", "note_file", "url"}
PATH_REF = re.compile(
    r"(?<![^/])(recording_\d{4}-\d{2}-\d{2}T\d{2}(?::|%3[aA])\d{2}(?::|%3[aA])\d{2}Z)(?=[._]|$)"
)


def digest_id(path):
    head = hashlib.md5(path.encode()).hexdigest().upper()
    return "-".join((head[:8], head[8:12], head[12:16], head[16:20], head[20:]))


def remap(value, stems, key=None):
    if isinstance(value, dict):
        return {k: remap(v, stems, k) for k, v in value.items()}
    if isinstance(value, list):
        return [remap(item, stems, key) for item in value]
    if isinstance(value, str) and key in PATH_KEYS:
        def replace(match):
            original = re.sub("%3[aA]", ":", match[0])
            return original.replace(":", "-") if original in stems else match[0]
        return PATH_REF.sub(replace, value)
    return value


def json_bytes(value):
    return (json.dumps(value, ensure_ascii=False, indent=2) + "\n").encode()


def write_atomic(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as handle:
        temporary = Path(handle.name)
        try:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
            info = path.stat()
            os.chmod(temporary, info.st_mode & 0o777)
            os.utime(temporary, ns=(info.st_atime_ns, info.st_mtime_ns))
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def plan(library):
    recordings = library / "Recordings"
    files = sorted(recordings.iterdir())
    moves = {}
    stems = set()
    for path in files:
        match = LEGACY.match(path.name)
        if path.is_file() and match:
            if path.is_symlink():
                raise ValueError(f"symlink in recording family: {path.name}")
            stems.add(match[1])
            moves[path] = path.with_name(match[1].replace(":", "-") + path.name[match.end():])

    occupied = {path.name.casefold() for path in files}
    for target in moves.values():
        name = target.name.casefold()
        if name in occupied:
            raise ValueError(f"destination already exists or collides: {target.name}")
        occupied.add(name)

    updates = {}
    metadata = [path for path in files if path.is_file() and path.suffix == ".json"]
    state = library / "sync/state.json"
    if state.is_file():
        metadata.append(state)
    for path in metadata if moves else []:
        original = json.loads(path.read_bytes())
        updated = remap(original, stems)
        if original != updated:
            updates[path] = json_bytes(updated)

    journal = library / "sync/state.json.journal.jsonl"
    if moves and journal.is_file():
        original = [json.loads(line) for line in journal.read_bytes().splitlines() if line.strip()]
        updated = remap(original, stems)
        if original != updated:
            updates[journal] = b"".join((json.dumps(item, ensure_ascii=False) + "\n").encode() for item in updated)
    return moves, updates


def apply(library, moves, updates):
    backup = Path(tempfile.mkdtemp(prefix="legacy-recording-names-", dir=library))
    manifest = {}
    for source, target in moves.items():
        old = source.relative_to(library).as_posix()
        new = target.relative_to(library).as_posix()
        manifest[old] = {"path": new}
        if source.suffix == ".m4a" and not source.stem.endswith(("_micro", "_mini")):
            manifest[old].update(oldID=digest_id(old), newID=digest_id(new))
    (backup / "paths.json").write_bytes(json_bytes(manifest))
    for source in set(moves) | set(updates):
        snapshot = backup / source.relative_to(library)
        snapshot.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, snapshot)
    renamed = []
    written = []
    try:
        for source, target in moves.items():
            os.rename(source, target)
            renamed.append((source, target))
        for source, data in updates.items():
            target = moves.get(source, source)
            write_atomic(target, data)
            written.append((source, target))
    except BaseException:
        for source, target in reversed(written):
            write_atomic(target, (backup / source.relative_to(library)).read_bytes())
        for source, target in reversed(renamed):
            os.rename(target, source)
        raise
    print(f"Backup and path map: {backup}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--library", type=Path, required=True)
    parser.add_argument("--apply", action="store_true", help="write changes; close Wimm and pause sync first")
    args = parser.parse_args()
    library = args.library.resolve(strict=True)
    try:
        moves, updates = plan(library)
        print(f"{len(moves)} file(s) to rename; {len(updates)} data file(s) to update")
        if args.apply and (moves or updates):
            apply(library, moves, updates)
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
