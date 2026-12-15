import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('app_update_cache', Path(__file__).parents[1] / 'app_update_cache.py')
cache = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cache)


class UpdateCacheTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.binary = self.root / '.build/release/wimm'
        self.cli = self.binary.with_name('WimmCLI')
        for path in (self.binary, self.cli, self.root / 'Wimm.app/Contents/MacOS/Wimm',
                     self.root / 'WimmCLI.app/Contents/MacOS/WimmCLI'):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text('executable')
        self.addCleanup(patch.stopall)
        patch.object(Path, 'home', return_value=self.root / 'home').start()
        patch.dict(os.environ, {}, clear=True).start()
        self.run = patch.object(cache.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, stdout='42')).start()

    def action(self, action):
        with patch('sys.argv', ['cache', action, '--root', str(self.root),
                                '--binary', str(self.binary), '--cli', str(self.cli)]):
            return cache.main()

    def test_unchanged_update_and_no_plaintext_secrets(self):
        os.environ['GEMINI_API_KEY'] = 'test-secret-never-persist'
        self.assertEqual(self.action('record'), 0)
        self.assertEqual(self.action('check'), 0)
        receipt = self.root / '.build/wimm-update-receipt.json'
        self.assertNotIn('test-secret', receipt.read_text())

    def test_changed_binary_with_preserved_timestamp(self):
        self.assertEqual(self.action('record'), 0)
        stat = self.binary.stat()
        self.binary.write_text('changed executable')
        os.utime(self.binary, ns=(stat.st_atime_ns, stat.st_mtime_ns))
        self.assertEqual(self.action('check'), 1)

    def test_resource_added_and_removed(self):
        resource = self.binary.parent / 'Resources.bundle/data'
        resource.parent.mkdir()
        resource.write_text('resource')
        self.assertEqual(self.action('record'), 0)
        resource.unlink()
        self.assertEqual(self.action('check'), 1)
        resource.write_text('resource')
        self.assertEqual(self.action('check'), 0)
        resource.with_name('new').write_text('new')
        self.assertEqual(self.action('check'), 1)

    def test_changed_signing_settings_or_output(self):
        self.assertEqual(self.action('record'), 0)
        os.environ['CODESIGN_ID'] = 'another identity'
        self.assertEqual(self.action('check'), 1)
        del os.environ['CODESIGN_ID']
        (self.root / 'Wimm.app/Contents/MacOS/Wimm').write_text('tampered')
        self.assertEqual(self.action('check'), 1)

    def test_invalid_signature_never_reused_or_recorded(self):
        self.assertEqual(self.action('record'), 0)
        self.run.side_effect = lambda args, **kw: subprocess.CompletedProcess(args, 1 if args[0] == 'codesign' else 0, stdout='42')
        self.assertEqual(self.action('check'), 1)
        self.assertEqual(self.action('record'), 1)

    def test_studio_has_separate_receipt_and_tracks_packaging_inputs(self):
        app = self.root / 'Wimm Studio.app/Contents/MacOS/wimm-studio'
        app.parent.mkdir(parents=True)
        app.write_text('studio')
        args = ['cache', 'record', '--kind', 'studio', '--root', str(self.root),
                '--binary', str(self.binary)]
        with patch('sys.argv', args):
            self.assertEqual(cache.main(), 0)
        args[1] = 'check'
        with patch('sys.argv', args):
            self.assertEqual(cache.main(), 0)
            entitlements = self.root / 'WimmLocal.entitlements'
            entitlements.write_text('changed permissions')
            self.assertEqual(cache.main(), 1)
        self.assertTrue((self.root / '.build/studio-update-receipt.json').is_file())
        self.assertFalse((self.root / '.build/wimm-update-receipt.json').exists())

    def test_studio_repackages_when_rust_changes_or_is_disabled(self):
        def digest():
            return cache.input_digest(self.root, self.binary, self.cli, kind='studio')
        swift = digest()
        dylib = self.root / 'libwimm_core.dylib'
        dylib.write_bytes(b'v1')
        os.environ['WIMM_STUDIO_DYLIB'] = str(dylib)
        first = digest()
        self.assertNotEqual(first, swift)
        dylib.write_bytes(b'v2')
        self.assertNotEqual(first, digest())
        del os.environ['WIMM_STUDIO_DYLIB']
        self.assertEqual(swift, digest())

    def test_studio_repackages_when_worker_changes(self):
        def digest():
            return cache.input_digest(self.root, self.binary, self.cli, kind='studio')
        before = digest()
        worker = self.root / 'wimm-worker'
        worker.write_bytes(b'v1')
        with patch.dict(os.environ, WIMM_STUDIO_WORKER=str(worker)):
            first = digest()
            self.assertNotEqual(before, first)
            worker.write_bytes(b'v2')
            self.assertNotEqual(first, digest())
        self.assertEqual(before, digest())

    def test_no_receipt_is_a_cache_miss(self):
        self.assertEqual(self.action('check'), 1)

    def test_studio_signing_changes_invalidate_package(self):
        original = cache.input_digest(self.root, self.binary, None, 'studio')
        os.environ['CODESIGN_ID'] = 'Apple Development: Test'
        signed = cache.input_digest(self.root, self.binary, None, 'studio')
        self.assertNotEqual(original, signed)
        os.environ['WIMM_BUILD_SIGNING_IDENTITIES'] = 'new certificate'
        self.assertNotEqual(signed, cache.input_digest(self.root, self.binary, None, 'studio'))

    def test_cache_script_edits_invalidate_studio_but_keep_helpers(self):
        script = self.root / 'scripts/app_update_cache.py'
        script.parent.mkdir()
        for kind in ('parakeet', 'tera', 'studio'):
            with self.subTest(kind=kind):
                script.write_text('studio packaging v1')
                before = cache.input_digest(self.root, self.binary, None, kind)
                script.write_text('studio packaging v2')
                after = cache.input_digest(self.root, self.binary, None, kind)
                if kind == 'studio':
                    self.assertNotEqual(before, after)
                else:
                    self.assertEqual(before, after)

    def test_parakeet_receipt_ignores_unrelated_app_and_package_changes(self):
        runtime_file = self.root / 'Packages/WimmCore/Sources/WimmParakeetRuntime/Loader.swift'
        helper_src = self.root / 'Sources/WimmParakeet/main.swift'
        script_file = self.root / 'scripts/make_parakeet.sh'
        installed = self.root / 'home/.local/share/wimm/WimmParakeet'
        for path, text in (
            (runtime_file, 'runtime v1'),
            (helper_src, 'main v1'),
            (script_file, 'script v1'),
            (installed, 'signed helper'),
        ):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)

        resolved = self.root / 'Package.resolved'
        resolved.write_text(
            '{"pins":['
            '{"identity":"fluidaudio","state":{"revision":"aaa"}},'
            '{"identity":"other-pkg","state":{"revision":"111"}}'
            ']}'
        )

        args = ['cache', 'record', '--kind', 'parakeet', '--root', str(self.root), '--app', str(installed)]
        with patch('sys.argv', args):
            self.assertEqual(cache.main(), 0)

        args[1] = 'check'
        with patch('sys.argv', args):
            self.assertEqual(cache.main(), 0)

        # Changing unrelated Studio code or an unrelated SwiftPM pin must NOT invalidate WimmParakeet.
        studio_file = self.root / 'Apps/WimmStudio/Sources/WimmStudio/WimmStudioApp.swift'
        studio_file.parent.mkdir(parents=True, exist_ok=True)
        studio_file.write_text('edited studio')
        resolved.write_text(
            '{"pins":['
            '{"identity":"fluidaudio","state":{"revision":"aaa"}},'
            '{"identity":"other-pkg","state":{"revision":"222"}}'
            ']}'
        )
        with patch('sys.argv', args):
            self.assertEqual(cache.main(), 0)

        # Changing WimmParakeetRuntime or FluidAudio's pin MUST invalidate the receipt.
        runtime_file.write_text('runtime v2')
        with patch('sys.argv', args):
            self.assertEqual(cache.main(), 1)
        runtime_file.write_text('runtime v1')
        with patch('sys.argv', args):
            self.assertEqual(cache.main(), 0)

        resolved.write_text(
            '{"pins":['
            '{"identity":"fluidaudio","state":{"revision":"bbb"}},'
            '{"identity":"other-pkg","state":{"revision":"222"}}'
            ']}'
        )
        with patch('sys.argv', args):
            self.assertEqual(cache.main(), 1)

    def test_tera_receipt_ignores_unrelated_app_and_parakeet_changes(self):
        runtime_file = self.root / 'Packages/WimmCore/Sources/WimmTeraRuntime/TeraCoreEngine.swift'
        helper_src = self.root / 'Sources/WimmTera/main.swift'
        script_file = self.root / 'scripts/make_tera.sh'
        installed = self.root / 'home/.local/share/wimm/WimmTera'
        for path, text in (
            (runtime_file, 'tera runtime v1'),
            (helper_src, 'tera main v1'),
            (script_file, 'tera script v1'),
            (installed, 'signed tera helper'),
        ):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)

        args = ['cache', 'record', '--kind', 'tera', '--root', str(self.root), '--app', str(installed)]
        with patch('sys.argv', args):
            self.assertEqual(cache.main(), 0)

        args[1] = 'check'
        with patch('sys.argv', args):
            self.assertEqual(cache.main(), 0)

        # Changing Studio or Parakeet must NOT invalidate WimmTera.
        for unrelated in (
            self.root / 'Apps/WimmStudio/Sources/WimmStudio/WimmStudioApp.swift',
            self.root / 'Packages/WimmCore/Sources/WimmParakeetRuntime/Loader.swift',
        ):
            unrelated.parent.mkdir(parents=True, exist_ok=True)
            unrelated.write_text('edited unrelated')
        with patch('sys.argv', args):
            self.assertEqual(cache.main(), 0)

        # Changing WimmTeraRuntime MUST invalidate WimmTera.
        runtime_file.write_text('tera runtime v2')
        with patch('sys.argv', args):
            self.assertEqual(cache.main(), 1)


if __name__ == '__main__':
    unittest.main()
