#!/usr/bin/env python3
"""Content receipts for the packaging step; SwiftPM still checks every build.

Only hashes are persisted. Never put environment values (including API keys)
into a receipt or diagnostic output.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess

ENV_KEYS = (
    'WIMM_APP_ENTITLEMENTS', 'WIMM_MAC_PROFILE', 'WIMM_MAC_BUNDLE_ID',
    'WIMM_CLI_BUNDLE_ID', 'WIMM_MARKETING_VERSION', 'WIMM_CURRENT_PROJECT_VERSION',
    'CODESIGN_ID', 'ALLOW_ADHOC', 'WIMM_BUILD_SIGNING_IDENTITIES',
    'WIMM_FAST_SYNC_RESOURCES',
    'GEMINI_API_KEY', 'GEMINI_API_KEYS', 'OPENROUTER_API_KEY', 'OPENROUTER_API_KEYS',
)


def digest_paths(paths):
    digest = hashlib.sha256()

    def add(path, label):
        digest.update(json.dumps(label).encode())
        if path.is_symlink():
            digest.update(b'link' + os.fsencode(os.readlink(path)))
        elif path.is_dir():
            digest.update(b'dir')
            for child in sorted(path.iterdir()):
                add(child, label + '/' + child.name)
        elif path.is_file():
            digest.update(b'file' + str(path.stat().st_mode & 0o111).encode())
            with path.open('rb') as handle:
                for block in iter(lambda: handle.read(1024 * 1024), b''):
                    digest.update(block)
        else:
            digest.update(b'missing')

    for label, path in sorted(paths.items()):
        add(path, label)
    return digest.hexdigest()


def fluidaudio_pin_digest(root):
    resolved = root / 'Package.resolved'
    if not resolved.is_file():
        return 'missing'
    try:
        data = json.loads(resolved.read_text())
        pins = data.get('pins', [])
        matched = [p for p in pins if str(p.get('identity', '')).lower() == 'fluidaudio']
        return hashlib.sha256(json.dumps(matched, sort_keys=True).encode()).hexdigest()
    except (OSError, ValueError):
        return 'invalid'


def input_digest(root, binary, cli, kind='wimm'):
    # Helper receipts gate compilation and ANE warm-up. Hash each helper's
    # installer, but keep edits to this shared packaging script out of its key.
    if kind == 'parakeet':
        paths = {str(p): p for p in (
            root / 'Packages/WimmCore/Sources/WimmParakeetRuntime',
            root / 'Sources/WimmParakeet',
            root / 'scripts/make_parakeet.sh',
        )}
        metadata = {key: os.environ.get(key, '') for key in (
            'CODESIGN_ID', 'ALLOW_ADHOC', 'WIMM_BUILD_SIGNING_IDENTITIES',
        )}
        metadata['fluidaudio_pin'] = fluidaudio_pin_digest(root)
        metadata['files'] = digest_paths(paths)
        return hashlib.sha256(json.dumps(metadata, sort_keys=True).encode()).hexdigest()
    if kind == 'tera':
        paths = {str(p): p for p in (
            root / 'Packages/WimmCore/Sources/WimmTeraRuntime',
            root / 'Sources/WimmTera',
            root / 'scripts/make_tera.sh',
        )}
        metadata = {key: os.environ.get(key, '') for key in (
            'CODESIGN_ID', 'ALLOW_ADHOC', 'WIMM_BUILD_SIGNING_IDENTITIES',
        )}
        metadata['files'] = digest_paths(paths)
        return hashlib.sha256(json.dumps(metadata, sort_keys=True).encode()).hexdigest()
    if kind == 'studio':
        paths = {str(p): p for p in (
            binary, root / 'scripts/make_studio.sh', root / 'scripts/app_update_cache.py',
            root / 'WimmLocal.entitlements', root / 'WimmDevCloud.entitlements',
            root / 'Apps/WimmStudio/Info.plist',
        )}
        if os.environ.get('WIMM_STUDIO_DYLIB'):
            paths['studio-search'] = Path(os.environ['WIMM_STUDIO_DYLIB'])
        if os.environ.get('WIMM_STUDIO_WORKER'):
            paths['studio-worker'] = Path(os.environ['WIMM_STUDIO_WORKER'])
        for name in ('FluidAudio_FluidAudio.bundle', 'WimmCore_WimmInfrastructure.bundle'):
            path = binary.parent / name
            paths[str(path)] = path
        # The CloudKit profile make_studio.sh embeds, found the same way as
        # for the old Wimm app; a newly installed or renewed profile must repackage.
        for directory in ('Library/Developer/Xcode/UserData/Provisioning Profiles',
                          'Library/MobileDevice/Provisioning Profiles'):
            for path in (Path.home() / directory).glob('*.provisionprofile'):
                paths[str(path)] = path
        if os.environ.get('WIMM_MAC_PROFILE'):
            path = Path(os.environ['WIMM_MAC_PROFILE']).resolve()
            paths[str(path)] = path
        metadata = {key: os.environ.get(key, '') for key in (
            'CODESIGN_ID', 'ALLOW_ADHOC', 'WIMM_BUILD_SIGNING_IDENTITIES',
        )}
        metadata['files'] = digest_paths(paths)
        return hashlib.sha256(json.dumps(metadata, sort_keys=True).encode()).hexdigest()
    paths = {str(p): p for p in (
        binary, cli, root / 'AppBundle/Info.plist',
        root / 'Sources/WimmCLI/Info.plist', root / 'Sources/WimmCLI/entitlements.plist',
        root / 'scripts/make_app.sh', root / 'scripts/app_update_cache.py',
        root / 'Assets/Wimm.icns', root / 'Wimm.icns',
        Path('/System/Library/Frameworks/Automator.framework/Versions/A/Resources/Speech.icns'),
        root / 'Packages/WimmCore/Sources/WimmInfrastructure/Resources/Prompts',
    )}
    if not (root / 'Packages/WimmCore/Sources/WimmInfrastructure/Resources/Prompts').is_dir():
        for base in ('Sources', 'Packages'):
            for path in (root / base).glob('**/Resources/Prompts'):
                paths[str(path)] = path
    for path in root.glob('Wimm*.entitlements'):
        paths[str(path)] = path
    for path in binary.parent.glob('*.bundle'):
        paths[str(path)] = path
    # Match the profile search performed by make_app.sh, including newly added
    # profiles. Explicit paths are inputs too, even when outside the checkout.
    for directory in ('Library/Developer/Xcode/UserData/Provisioning Profiles',
                      'Library/MobileDevice/Provisioning Profiles'):
        for path in (Path.home() / directory).glob('*.provisionprofile'):
            paths[str(path)] = path
    for key in ('WIMM_APP_ENTITLEMENTS', 'WIMM_MAC_PROFILE'):
        if os.environ.get(key):
            path = Path(os.environ[key]).resolve()
            paths[str(path)] = path
    revision = subprocess.run(
        ['git', '-C', str(root), 'rev-list', '--count', 'HEAD'],
        capture_output=True, text=True,
    ).stdout.strip()
    metadata = {key: os.environ.get(key, '') for key in ENV_KEYS}
    metadata['revision'] = revision or '1'
    metadata['files'] = digest_paths(paths)
    return hashlib.sha256(json.dumps(metadata, sort_keys=True).encode()).hexdigest()


def app_paths(root, kind='wimm', app=None):
    if kind == 'parakeet':
        target = app or (Path.home() / '.local/share/wimm/WimmParakeet')
        paths = {'WimmParakeet': target}
        bundle = target.parent / 'FluidAudio_FluidAudio.bundle'
        if bundle.exists():
            paths['FluidAudio_FluidAudio.bundle'] = bundle
        return paths
    if kind == 'tera':
        target = app or (Path.home() / '.local/share/wimm/WimmTera')
        return {'WimmTera': target}
    if kind == 'studio':
        return {'Wimm Studio.app': app or root / 'Wimm Studio.app'}
    return {name: root / name for name in ('Wimm.app', 'WimmCLI.app')}


def output_digest(root, kind='wimm', app=None):
    return digest_paths(app_paths(root, kind, app))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('check', 'record'))
    parser.add_argument('--root', type=Path, required=True)
    parser.add_argument('--binary', type=Path)
    parser.add_argument('--cli', type=Path)
    parser.add_argument('--kind', choices=('wimm', 'studio', 'parakeet', 'tera'), default='wimm')
    parser.add_argument('--app', type=Path, help='installed bundle or helper path')
    args = parser.parse_args()
    if args.kind not in ('parakeet', 'tera') and args.binary is None:
        parser.error('--binary is required')
    if args.kind == 'wimm' and args.cli is None:
        parser.error('--cli is required for Wimm')
    receipt = args.root / f'.build/{args.kind}-update-receipt.json'
    try:
        current = {'schema': 1, 'inputs': input_digest(args.root, args.binary, args.cli, args.kind),
                   'outputs': output_digest(args.root, args.kind, args.app)}
        if args.action == 'check':
            if json.loads(receipt.read_text()) != current:
                return 1
        # A receipt never substitutes for checking the installed signatures.
        if args.kind == 'parakeet':
            verify_targets = [app_paths(args.root, args.kind, args.app)['WimmParakeet']]
        elif args.kind == 'tera':
            verify_targets = [app_paths(args.root, args.kind, args.app)['WimmTera']]
        else:
            verify_targets = list(app_paths(args.root, args.kind, args.app).values())
        for path in verify_targets:
            if not path.exists():
                return 1
            cmd = (['codesign', '--verify', '--strict', str(path)]
                   if args.kind in ('parakeet', 'tera')
                   else ['codesign', '--verify', '--deep', '--strict', str(path)])
            result = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if result.returncode:
                return 1
        if args.action == 'record':
            receipt.parent.mkdir(parents=True, exist_ok=True)
            staged = receipt.with_suffix(f'.{os.getpid()}.tmp')
            staged.write_text(json.dumps(current) + '\n')
            staged.replace(receipt)
        return 0
    except (OSError, ValueError):
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
