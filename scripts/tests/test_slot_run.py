"""scripts/slot_run.sh on a throwaway repository: no real slot, no compiler.

Every test builds its own repository with a main checkout and a linked worktree under a
temporary folder; the slots land beside it (<temp>/proj-slots), never in ~/Projects.
"""
import importlib.util
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('slot_run', SCRIPTS / 'slot_run.py')
slot_run = importlib.util.module_from_spec(spec)
spec.loader.exec_module(slot_run)


def hook_line(script, marker):
    """The very line a real script uses, so the test fails when it stops working."""
    lines = [line for line in (SCRIPTS / script).read_text().splitlines() if marker in line]
    assert len(lines) == 1, (script, marker, lines)
    return lines[0]


SLOT_LINE = hook_line('test_wimm_fast.sh', 'slot_run.sh" "$0"')
RUST_SLOT_LINES = '\n'.join(
    line for line in (SCRIPTS.parent / 'Rust/scripts/check-recall.sh').read_text().splitlines()
    if 'slot_run' in line and not line.startswith('#'))
MAIN_LINE = hook_line('make_cli.sh', '--require-main')
HOLD = 'pwd -P > "$1"; echo $$ > "$1.pid"; while [ ! -e "$2" ]; do sleep 0.05; done'


class SlotRunTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(os.path.realpath(tempfile.mkdtemp(prefix='wimm-slot-test.')))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.running = []
        self.addCleanup(self.stop_all)
        self.env = {
            'PATH': f"{self.tmp / 'bin'}:{os.environ['PATH']}", 'HOME': str(self.tmp / 'home'),
            'GIT_CONFIG_GLOBAL': os.devnull, 'GIT_CONFIG_NOSYSTEM': '1',
            'GIT_AUTHOR_NAME': 'Test', 'GIT_AUTHOR_EMAIL': 'test@example.com',
            'GIT_COMMITTER_NAME': 'Test', 'GIT_COMMITTER_EMAIL': 'test@example.com',
            'WIMM_SLOT_MIN_FREE_GB': '0', 'WIMM_SLOT_POLL': '0.05',
        }
        (self.tmp / 'bin').mkdir()
        (self.tmp / 'home').mkdir()
        self.main = self.tmp / 'proj'
        self.slots = self.tmp / 'proj-slots'
        scripts = self.main / 'scripts'
        scripts.mkdir(parents=True)
        for name in ('slot_run.sh', 'slot_run.py', 'build_budget.sh'):
            shutil.copy(SCRIPTS / name, scripts / name)
        self.script('probe.sh', f'{SLOT_LINE}\npwd -P > "$PROBE_OUT"\necho "args:$*"\n')
        self.script('release.sh', f'{MAIN_LINE}\necho ran\n')
        self.script('where.sh', 'cd "$(dirname "$0")" && pwd -P > "$WHERE_OUT"\n')
        (self.main / '.gitignore').write_text('.build/\nignored.txt\nAppBundle/\n')
        (self.main / 'tracked.txt').write_text('committed\n')
        (self.main / 'sub').mkdir()
        (self.main / 'sub/keep.txt').write_text('keep\n')
        (self.main / 'Rust').mkdir()
        (self.main / 'Rust/.gitignore').write_text('/target\n')
        self.git(self.main, 'init', '-q')
        self.git(self.main, 'symbolic-ref', 'HEAD', 'refs/heads/main')
        self.git(self.main, 'add', '-A')
        self.git(self.main, 'commit', '-q', '-m', 'start')
        self.wt = self.worktree('wt')

    def script(self, name, body):
        path = self.main / 'scripts' / name
        path.write_text('#!/usr/bin/env bash\nset -euo pipefail\n' + body)
        path.chmod(0o755)

    def worktree(self, name):
        self.git(self.main, 'worktree', 'add', '-q', '-b', name, str(self.tmp / name))
        return self.tmp / name

    def git(self, cwd, *args):
        return subprocess.run(['git', *args], cwd=cwd, env=self.env, check=True,
                              capture_output=True, text=True).stdout.strip()

    def run_in(self, cwd, *command, **extra):
        return subprocess.run(list(command), cwd=cwd, env={**self.env, **extra}, text=True,
                              capture_output=True, stdin=subprocess.DEVNULL, timeout=60)

    def slot_run(self, checkout, *command, cwd=None, **extra):
        return self.run_in(cwd or checkout, str(checkout / 'scripts/slot_run.sh'), *command, **extra)

    def start(self, checkout, *command, errors=None, **extra):
        sink = open(errors, 'w') if errors else None
        process = subprocess.Popen([str(checkout / 'scripts/slot_run.sh'), *command], cwd=checkout,
                                   env={**self.env, **extra}, text=True, stdin=subprocess.DEVNULL,
                                   stdout=subprocess.PIPE, stderr=sink or subprocess.PIPE)
        if sink:
            sink.close()  # the process has its own copy
        self.running.append(process)
        return process

    def hold(self, checkout, name, **extra):
        """A command that sits in its slot until <name>.go appears; returns once it is there."""
        out = self.tmp / name
        process = self.start(checkout, 'sh', '-c', HOLD, 'hold', str(out), str(out) + '.go', **extra)
        self.wait_for(lambda: (self.tmp / (name + '.pid')).exists(), f'{name} never started')
        return process, Path(out.read_text().strip())

    def let_go(self, name, process):
        (self.tmp / (name + '.go')).write_text('')
        return process.communicate(timeout=30)

    def stop_all(self):
        for process in self.running:
            if process.poll() is None:
                process.kill()
            process.communicate()
        for pid_file in self.tmp.glob('*.pid'):
            try:
                os.kill(int(pid_file.read_text()), signal.SIGKILL)
            except (OSError, ValueError):
                pass

    def wait_for(self, done, message, seconds=20):
        until = time.time() + seconds
        while not done():
            self.assertLess(time.time(), until, message)
            time.sleep(0.02)

    def start_waiter(self, checkout, out, **extra):
        """A caller that has really reached the busy slots and says it waits."""
        errors = self.tmp / 'waiter.err'
        waiting = self.start(checkout, 'sh', '-c', 'pwd -P > "$1"', 'x', str(out), errors=errors, **extra)
        self.wait_for(lambda: 'waiting for a free build slot' in errors.read_text(), 'the caller never waited')
        self.assertIsNone(waiting.poll())
        return waiting, errors

    def leases(self):
        return sorted(p.name for p in (self.slots / '.state').glob('*.lease'))

    # --- where a command runs ---

    def test_main_checkout_runs_in_place(self):
        done = self.slot_run(self.main, 'pwd', '-P')
        self.assertEqual((done.returncode, done.stdout.strip()), (0, str(self.main)))
        self.assertFalse(self.slots.exists())
        self.assertEqual(self.slot_run(self.main, '--here').returncode, 0)
        self.assertEqual(self.slot_run(self.wt, '--here').returncode, 1)

    def test_worktree_runs_in_a_slot_and_frees_it(self):
        raw = self.tmp / 'raw'
        done = self.slot_run(self.wt, 'sh', '-c', 'pwd -P; pwd -P >&2; pwd -P > "$1"', 'x', str(raw))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(raw.read_text().strip(), str(self.slots / '1'))
        # The slot's path is printed as the caller's on both streams.
        self.assertEqual(done.stdout.strip(), str(self.wt))
        self.assertEqual(done.stderr.strip().splitlines()[-1], str(self.wt))
        self.assertEqual(self.leases(), [])
        self.assertFalse((self.slots / '2').exists())

    def test_same_relative_folder_and_arguments_move_to_the_slot(self):
        raw = self.tmp / 'raw'
        done = self.slot_run(self.wt, 'sh', '-c', 'pwd -P > "$1"; echo "$2" >> "$1"', 'x', str(raw),
                             str(self.wt / 'tracked.txt'), cwd=self.wt / 'sub')
        self.assertEqual(done.returncode, 0, done.stderr)
        slot = self.slots / '1'
        self.assertEqual(raw.read_text().split(), [str(slot / 'sub'), str(slot / 'tracked.txt')])

    def test_off_mode_runs_in_place(self):
        done = self.slot_run(self.wt, 'pwd', '-P', WIMM_SLOT_MODE='off')
        self.assertEqual((done.returncode, done.stdout.strip()), (0, str(self.wt)))
        self.assertFalse(self.slots.exists())

    def test_exit_code_and_missing_command(self):
        self.assertEqual(self.slot_run(self.wt, 'sh', '-c', 'exit 7').returncode, 7)
        self.assertEqual(self.slot_run(self.wt, 'no-such-command-here').returncode, 127)
        self.assertEqual(self.leases(), [])

    # --- the snapshot ---

    def test_snapshot_carries_uncommitted_and_new_files_and_leaves_the_caller_alone(self):
        (self.wt / 'tracked.txt').write_text('edited, not committed\n')
        (self.wt / 'new.txt').write_text('new, staged\n')
        (self.wt / 'fresh.txt').write_text('new, never added\n')
        (self.wt / 'newdir').mkdir()
        (self.wt / 'newdir/deep.txt').write_text('new folder\n')
        (self.wt / 'ignored.txt').write_text('ignored\n')
        (self.wt / 'sub/keep.txt').unlink()
        self.git(self.wt, 'add', 'new.txt')
        before = [self.git(self.wt, *args) for args in (('status', '--porcelain'), ('rev-parse', 'HEAD'),
                                                        ('diff', '--cached'), ('branch', '--show-current'))]
        done = self.slot_run(self.wt, 'sh', '-c', 'cat tracked.txt new.txt fresh.txt newdir/deep.txt; '
                                                  'ls ignored.txt sub/keep.txt 2>/dev/null; true')
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, 'edited, not committed\nnew, staged\nnew, never added\nnew folder\n')
        after = [self.git(self.wt, *args) for args in (('status', '--porcelain'), ('rev-parse', 'HEAD'),
                                                       ('diff', '--cached'), ('branch', '--show-current'))]
        self.assertEqual(before, after)
        self.assertIn('?? fresh.txt', after[0])
        self.assertIn('?? newdir/', after[0])
        self.assertEqual((self.wt / 'tracked.txt').read_text(), 'edited, not committed\n')

    def test_next_run_resets_the_slot_but_keeps_build_output(self):
        self.assertEqual(self.slot_run(self.wt, 'true').returncode, 0)
        slot = self.slots / '1'
        (slot / 'junk.txt').write_text('left by a command\n')
        (slot / 'tracked.txt').write_text('changed in the slot\n')
        for folder in ('.build', 'Rust/target/debug', 'Packages/WimmCore/.build'):
            (slot / folder).mkdir(parents=True)
            (slot / folder / 'output').write_text('built\n')
        done = self.slot_run(self.wt, 'cat', 'tracked.txt')
        self.assertEqual(done.stdout, 'committed\n', done.stderr)
        self.assertFalse((slot / 'junk.txt').exists())
        self.assertTrue((slot / '.build/output').exists())
        self.assertTrue((slot / 'Rust/target/debug/output').exists())
        self.assertFalse((slot / 'Packages/WimmCore/.build').exists())

    def test_the_main_checkouts_app_bundle_is_copied_into_the_slot_on_every_run(self):
        read = ['sh', '-c', 'cat AppBundle/DevInfo.plist']
        done = self.slot_run(self.wt, *read)
        self.assertEqual((done.returncode, done.stdout), (1, ''))
        self.assertIn('AppBundle/ is missing in the main checkout', done.stderr)
        (self.main / 'AppBundle').mkdir()
        (self.main / 'AppBundle/DevInfo.plist').write_text('first\n')
        done = self.slot_run(self.wt, *read)
        self.assertEqual((done.returncode, done.stdout), (0, 'first\n'), done.stderr)
        self.assertNotIn('missing', done.stderr)
        self.assertNotIn('NOT copied back', done.stderr)  # ignored: no change to report
        (self.main / 'AppBundle/DevInfo.plist').write_text('edited\n')
        (self.slots / '1/AppBundle/stale.plist').write_text('left in the slot\n')
        done = self.slot_run(self.wt, *read)
        self.assertEqual(done.stdout, 'edited\n', done.stderr)
        self.assertFalse((self.slots / '1/AppBundle/stale.plist').exists())
        self.assertFalse((self.wt / 'AppBundle').exists())

    def test_changes_made_in_the_slot_are_listed_and_kept_as_a_patch(self):
        done = self.slot_run(self.wt, 'sh', '-c', 'echo resolved >> tracked.txt; echo made > made.txt')
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn('NOT copied back', done.stderr)
        self.assertIn('M\ttracked.txt', done.stderr)
        self.assertIn('A\tmade.txt', done.stderr)
        self.assertEqual((self.wt / 'tracked.txt').read_text(), 'committed\n')
        patch = Path(self.git(self.wt, 'rev-parse', '--git-dir')) / 'wimm-slot-changes.patch'
        self.git(self.wt, 'apply', str(patch))
        self.assertEqual((self.wt / 'tracked.txt').read_text(), 'committed\nresolved\n')
        self.assertEqual((self.wt / 'made.txt').read_text(), 'made\n')
        # A run that changes nothing leaves no patch of an earlier one behind.
        quiet = self.slot_run(self.wt, 'true')
        self.assertNotIn('NOT copied back', quiet.stderr)
        self.assertFalse(patch.exists())

    @unittest.skipUnless(sys.platform == 'darwin', 'APFS clone')
    def test_new_slot_starts_from_the_main_checkouts_rust_output(self):
        for folder in ('debug', 'release'):
            (self.main / 'Rust/target' / folder).mkdir(parents=True)
            (self.main / 'Rust/target' / folder / 'artifact').write_text(folder)
        self.assertEqual(self.slot_run(self.wt, 'true').returncode, 0)
        target = self.slots / '1/Rust/target'
        self.assertEqual((target / 'debug/artifact').read_text(), 'debug')
        self.assertFalse((target / 'release').exists())
        # An existing slot is never seeded: its unchanged sources are older than the clone.
        shutil.rmtree(target)
        self.assertEqual(self.slot_run(self.wt, 'true').returncode, 0)
        self.assertFalse(target.exists())

    # --- leases ---

    def test_dead_holder_does_not_keep_a_slot(self):
        gone = subprocess.Popen(['true'])
        gone.wait()
        lease = self.slots / '.state/slot-1.lease'
        lease.mkdir(parents=True)
        (lease / 'info').write_text(f'pid={gone.pid}\npgid=0\ncaller=/somewhere\ncommand=old\nstarted=1\n')
        done = self.slot_run(self.wt, 'pwd', '-P', WIMM_SLOTS='1')
        self.assertEqual((done.returncode, done.stdout.strip()), (0, str(self.wt)), done.stderr)
        self.assertNotIn('waiting', done.stderr)
        self.assertEqual(self.leases(), [])

    def test_a_live_pid_that_is_another_process_does_not_keep_a_slot(self):
        lease = self.slots / '.state/slot-1.lease'
        lease.mkdir(parents=True)
        (lease / 'info').write_text(f'pid={os.getpid()}\npid_start=Thu Jan  1 00:00:00 1970\n'
                                    'pgid=0\ncaller=/somewhere\ncommand=old\nstarted=1\n')
        done = self.slot_run(self.wt, 'pwd', '-P', WIMM_SLOTS='1')
        self.assertEqual((done.returncode, done.stdout.strip()), (0, str(self.wt)), done.stderr)

    def test_a_lease_of_an_earlier_boot_does_not_keep_a_slot(self):
        lease = self.slots / '.state/slot-1.lease'
        lease.mkdir(parents=True)
        (lease / 'info').write_text(f'pid={os.getpid()}\npgid=0\nboot=another-boot\ncaller=/x\nstarted=1\n')
        if not slot_run.boot_id():
            self.skipTest('no boot id here')
        done = self.slot_run(self.wt, 'true', WIMM_SLOTS='1')
        self.assertEqual(done.returncode, 0, done.stderr)

    def test_start_time_reads_the_same_in_any_locale_and_zone(self):
        plain = slot_run.started_at(os.getpid())
        self.assertTrue(plain)
        saved = dict(os.environ)
        try:
            os.environ.update(LC_ALL='ru_RU.UTF-8', LANG='ru_RU.UTF-8', TZ='Asia/Tokyo')
            self.assertEqual(slot_run.started_at(os.getpid()), plain)
        finally:
            os.environ.clear()
            os.environ.update(saved)

    def test_a_lock_left_by_a_killed_git_does_not_break_the_slot(self):
        self.assertEqual(self.slot_run(self.wt, 'true').returncode, 0)
        slot = self.slots / '1'
        folder = Path(self.git(slot, 'rev-parse', '--absolute-git-dir'))
        (folder / 'index.lock').write_text('')
        (slot / '.build').mkdir()
        (slot / '.build/output').write_text('built\n')
        done = self.slot_run(self.wt, 'cat', 'tracked.txt')
        self.assertEqual((done.returncode, done.stdout), (0, 'committed\n'), done.stderr)
        self.assertTrue((slot / '.build/output').exists())

    def test_a_slot_git_cannot_check_out_is_made_again_with_its_build(self):
        self.assertEqual(self.slot_run(self.wt, 'true').returncode, 0)
        slot = self.slots / '1'
        (slot / '.build').mkdir()
        (slot / '.build/output').write_text('built\n')
        (slot / '.git').write_text('gitdir: /nowhere\n')
        done = self.slot_run(self.wt, 'cat', 'tracked.txt')
        self.assertEqual((done.returncode, done.stdout), (0, 'committed\n'), done.stderr)
        self.assertIn('made again', done.stderr)
        self.assertEqual((slot / '.build/output').read_text(), 'built\n')

    def test_a_creation_killed_half_way_does_not_block_the_slot(self):
        slot = self.slots / '1'
        self.slots.mkdir()
        self.git(self.main, 'worktree', 'add', '-q', '--detach', str(slot))
        self.git(self.main, 'worktree', 'lock', '--reason', 'initializing', str(slot))
        shutil.rmtree(slot)
        done = self.slot_run(self.wt, 'cat', 'tracked.txt')
        self.assertEqual((done.returncode, done.stdout), (0, 'committed\n'), done.stderr)

    def test_ignored_files_left_in_a_slot_stay_there(self):
        other = self.worktree('wt2')
        self.slot_run(self.wt, 'sh', '-c', 'echo from-wt > ignored.txt', WIMM_SLOTS='1')
        done = self.slot_run(other, 'cat', 'ignored.txt', WIMM_SLOTS='1')
        self.assertEqual(done.stdout, 'from-wt\n', 'the doc says ignored files stay; change both together')

    def test_three_callers_started_at_once_take_different_slots(self):
        trees = [self.wt, self.worktree('wt2'), self.worktree('wt3')]
        names = ['a', 'b', 'c']
        processes = []
        for tree, name in zip(trees, names):
            out = self.tmp / name
            processes.append(self.start(tree, 'sh', '-c', HOLD, 'hold', str(out), str(out) + '.go',
                                        WIMM_SLOTS='3'))
        for name in names:
            self.wait_for(lambda: (self.tmp / (name + '.pid')).exists(), f'{name} never started')
        used = {Path((self.tmp / name).read_text().strip()) for name in names}
        self.assertEqual(used, {self.slots / str(n) for n in (1, 2, 3)})
        for name, process in zip(names, processes):
            self.let_go(name, process)
            self.assertEqual(process.returncode, 0)
        self.assertEqual(self.leases(), [])

    def test_two_callers_at_once_take_different_slots_and_come_back_to_them(self):
        other = self.worktree('wt2')
        first, first_slot = self.hold(self.wt, 'a')
        second, second_slot = self.hold(other, 'b')
        self.assertEqual({first_slot, second_slot}, {self.slots / '1', self.slots / '2'})
        self.assertEqual(self.leases(), ['slot-1.lease', 'slot-2.lease'])
        status = self.slot_run(self.main, '--status').stdout
        self.assertIn(f'busy  slot 1: {self.wt}', status)
        self.assertIn(f'busy  slot 2: {other}', status)
        self.let_go('b', second)
        self.let_go('a', first)
        self.assertEqual(self.leases(), [])
        # Each worktree returns to the slot that holds its last build.
        raw = self.tmp / 'raw'
        for checkout, slot in ((other, second_slot), (self.wt, first_slot)):
            self.slot_run(checkout, 'sh', '-c', 'pwd -P > "$1"', 'x', str(raw))
            self.assertEqual(raw.read_text().strip(), str(slot))
        self.assertIn(f'free  slot 1: last used by {self.wt}', self.slot_run(self.wt, '--status').stdout)

    def test_a_free_warm_slot_is_reused_before_a_new_one_is_made(self):
        other = self.worktree('wt2')
        self.assertEqual(self.slot_run(self.wt, 'true').returncode, 0)
        done = self.slot_run(other, 'cat', 'tracked.txt')
        self.assertEqual(done.stdout, 'committed\n', done.stderr)
        self.assertFalse((self.slots / '2').exists())

    def test_waits_while_every_slot_is_busy(self):
        other = self.worktree('wt2')
        first, _ = self.hold(self.wt, 'a', WIMM_SLOTS='1')
        raw = self.tmp / 'raw'
        waiting, errors = self.start_waiter(other, raw, WIMM_SLOTS='1')
        self.assertFalse(raw.exists())
        self.assertIn(f'slot 1: {self.wt}', errors.read_text())
        self.let_go('a', first)
        waiting.communicate(timeout=30)
        self.assertEqual(waiting.returncode, 0, errors.read_text())
        self.assertEqual(raw.read_text().strip(), str(self.slots / '1'))
        self.assertFalse((self.slots / '2').exists())

    def test_a_signal_while_waiting_leaves_no_lease(self):
        other = self.worktree('wt2')
        first, _ = self.hold(self.wt, 'a', WIMM_SLOTS='1')
        waiting, _ = self.start_waiter(other, self.tmp / 'raw', WIMM_SLOTS='1')
        waiting.send_signal(signal.SIGINT)
        waiting.communicate(timeout=30)
        self.assertEqual(waiting.returncode, 128 + signal.SIGINT)
        self.assertEqual(self.leases(), ['slot-1.lease'])
        self.let_go('a', first)
        self.assertEqual(self.leases(), [])

    def test_a_signal_stops_the_command_and_frees_the_slot(self):
        process, _ = self.hold(self.wt, 'a')
        child = int((self.tmp / 'a.pid').read_text())
        process.send_signal(signal.SIGTERM)
        process.communicate(timeout=30)
        self.assertEqual(process.returncode, 128 + signal.SIGTERM)
        self.assertEqual(self.leases(), [])
        self.wait_for(lambda: not slot_run.exists(child), 'the command outlived its slot')

    def test_a_command_that_outlives_a_killed_holder_still_holds_the_slot(self):
        other = self.worktree('wt2')
        process, _ = self.hold(self.wt, 'a', WIMM_SLOTS='1')
        process.kill()
        process.communicate()
        raw = self.tmp / 'raw'
        waiting, _ = self.start_waiter(other, raw, WIMM_SLOTS='1')
        self.assertFalse(raw.exists(), 'the slot was taken from a running command')
        (self.tmp / 'a.go').write_text('')
        waiting.communicate(timeout=30)
        self.assertEqual(waiting.returncode, 0)
        self.assertEqual(raw.read_text().strip(), str(self.slots / '1'))

    # --- how the ordinary scripts get there ---

    def test_script_with_the_slot_line_moves_itself(self):
        out = self.tmp / 'probe'
        for checkout, cwd, command, expected in (
            (self.main, self.main, ['scripts/probe.sh', 'a', 'b'], self.main),
            (self.wt, self.wt, ['scripts/probe.sh', 'a', 'b'], self.slots / '1'),
            (self.wt, self.wt, ['bash', 'scripts/probe.sh', 'a', 'b'], self.slots / '1'),
            (self.wt, self.wt / 'scripts', ['bash', 'probe.sh', 'a', 'b'], self.slots / '1/scripts'),
            (self.wt, self.tmp, [str(self.wt / 'scripts/probe.sh'), 'a', 'b'], self.tmp),
        ):
            done = self.run_in(cwd, *command, PROBE_OUT=str(out))
            self.assertEqual((done.returncode, done.stdout), (0, 'args:a b\n'), (command, done.stderr))
            self.assertEqual(out.read_text().strip(), str(expected), command)
        # A marker inherited from another checkout does not keep the script here.
        done = self.run_in(self.wt, 'scripts/probe.sh', PROBE_OUT=str(out), WIMM_SLOT=str(self.main))
        self.assertEqual(out.read_text().strip(), str(self.slots / '1'), done.stderr)

    def test_rust_script_with_the_slot_line_moves_itself_and_runs_alone_in_a_mirror(self):
        self.assertEqual(RUST_SLOT_LINES.count('\n'), 1, RUST_SLOT_LINES)
        body = f'#!/usr/bin/env bash\nset -euo pipefail\n{RUST_SLOT_LINES}\n' \
            'pwd -P > "$PROBE_OUT"\necho "args:$*"\n'
        out = self.tmp / 'probe'
        mirror = self.tmp / 'mirror'
        for checkout, root, expected in (
            (self.main, self.main, self.main / 'Rust'),
            (self.wt, self.wt, self.slots / '1/Rust'),
            # A Rust tree without the repository's scripts/ (a mirror) runs in place.
            (None, mirror, mirror / 'Rust'),
        ):
            probe = root / 'Rust/scripts/probe.sh'
            probe.parent.mkdir(parents=True, exist_ok=True)
            probe.write_text(body)
            probe.chmod(0o755)
            done = self.run_in(root / 'Rust', 'scripts/probe.sh', '--rust-only', PROBE_OUT=str(out))
            self.assertEqual((done.returncode, done.stdout), (0, 'args:--rust-only\n'), (root, done.stderr))
            self.assertEqual(out.read_text().strip(), str(expected), root)

    def test_keep_cwd_moves_only_the_program(self):
        where = self.tmp / 'where'
        done = self.slot_run(self.wt, '--keep-cwd', 'scripts/where.sh', WHERE_OUT=str(where))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(where.read_text().strip(), str(self.slots / '1/scripts'))
        raw = self.tmp / 'raw'
        self.slot_run(self.wt, '--keep-cwd', 'sh', '-c', 'pwd -P > "$1"; echo "$2" >> "$1"', 'x',
                      str(raw), str(self.wt / 'tracked.txt'), cwd=self.wt / 'sub')
        self.assertEqual(raw.read_text().split(), [str(self.wt / 'sub'), str(self.wt / 'tracked.txt')])

    def test_release_scripts_refuse_outside_the_main_checkout(self):
        self.assertEqual(self.run_in(self.main, 'scripts/release.sh').stdout, 'ran\n')
        refused = self.run_in(self.wt, 'scripts/release.sh')
        self.assertEqual((refused.returncode, refused.stdout), (3, ''))
        self.assertIn('only in the main checkout', refused.stderr)
        self.assertEqual(self.run_in(self.wt, 'scripts/release.sh', WIMM_RELEASE_HERE='1').stdout, 'ran\n')
        # Not in a slot either: slots hold debug builds and tests only.
        in_slot = self.slot_run(self.wt, 'scripts/release.sh')
        self.assertEqual((in_slot.returncode, in_slot.stdout), (3, ''))

    def fake_swift(self):
        out = self.tmp / 'swift-ran'
        tool = self.tmp / 'bin/swift'
        tool.write_text(f'#!/bin/sh\n{{ pwd -P; echo "$@"; }} > "{out}"\necho "compiled in $(pwd -P)"\n')
        tool.chmod(0o755)
        return out

    def test_wimm_swift_goes_to_a_slot_from_bash_and_zsh(self):
        out = self.fake_swift()
        shells = ['bash'] + (['zsh'] if shutil.which('zsh') else [])
        for shell in shells:
            call = 'source scripts/build_budget.sh && wimm_swift test --filter Some'
            done = self.run_in(self.main, shell, '-c', call)
            self.assertEqual(done.returncode, 0, (shell, done.stderr))
            where, arguments = out.read_text().splitlines()
            self.assertEqual(where, str(self.main), shell)
            self.assertEqual(arguments, 'test --jobs 3 -Xswiftc -num-threads -Xswiftc 3 --filter Some')

            done = self.run_in(self.wt / 'sub', shell, '-c', call.replace('scripts/', '../scripts/'),
                               WIMM_BUILD_JOBS='2')
            self.assertEqual(done.returncode, 0, (shell, done.stderr))
            where, arguments = out.read_text().splitlines()
            self.assertEqual(where, str(self.slots / '1/sub'), shell)
            self.assertEqual(arguments, 'test --jobs 2 -Xswiftc -num-threads -Xswiftc 2 --filter Some')
            self.assertEqual(done.stdout, f'compiled in {self.wt}/sub\n')
            self.assertNotIn('has no .build', done.stderr)

            # A build's product stays in the slot: say so instead of failing later without a word.
            done = self.run_in(self.wt, shell, '-c', 'source scripts/build_budget.sh && wimm_swift build')
            self.assertEqual(done.returncode, 0, (shell, done.stderr))
            self.assertIn('this worktree has no .build', done.stderr)

            out.unlink()
            done = self.run_in(self.wt, shell, '-c', 'source scripts/build_budget.sh && wimm_swift build -c release')
            self.assertEqual(done.returncode, 3, (shell, done.stderr))
            self.assertIn('only in the main checkout', done.stderr)
            self.assertFalse(out.exists())
            # Inside a slot too: slots build debug and run tests only.
            done = self.slot_run(self.wt, shell, '-c', 'source scripts/build_budget.sh && wimm_swift build -c release')
            self.assertEqual(done.returncode, 3, (shell, done.stderr))
            self.assertFalse(out.exists())
            # In the main checkout a release build goes ahead.
            done = self.run_in(self.main, shell, '-c', 'source scripts/build_budget.sh && wimm_swift build -c release')
            self.assertEqual(done.returncode, 0, (shell, done.stderr))
        self.assertEqual(self.leases(), [])

    def test_an_archive_is_refused_outside_the_main_checkout(self):
        out = self.tmp / 'xcode-ran'
        tool = self.tmp / 'bin/xcodebuild'
        tool.write_text(f'#!/bin/sh\npwd -P > "{out}"\n')
        tool.chmod(0o755)
        for call in ('wimm_xcodebuild -scheme X archive', 'wimm_xcodebuild -scheme X -configuration release build'):
            done = self.run_in(self.wt, 'bash', '-c', 'source scripts/build_budget.sh && ' + call)
            self.assertEqual(done.returncode, 3, (call, done.stderr))
            self.assertFalse(out.exists(), call)
        done = self.run_in(self.wt, 'bash', '-c', 'source scripts/build_budget.sh && wimm_xcodebuild -scheme X build')
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(out.read_text().strip(), str(self.slots / '1'))

    @unittest.skipUnless(shutil.which('zsh'), 'zsh')
    def test_zsh_hooks_and_cdpath_do_not_spoil_the_checkout_path(self):
        out = self.fake_swift()
        call = 'chpwd() { echo "now in $PWD"; }; source scripts/build_budget.sh && wimm_swift test'
        done = self.run_in(self.main, 'zsh', '-f', '-c', call, CDPATH=str(self.wt))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(out.read_text().splitlines()[0], str(self.main))

    def test_failed_build_in_a_slot_keeps_its_exit_code(self):
        tool = self.tmp / 'bin/swift'
        tool.write_text('#!/bin/sh\necho "error: no" >&2\nexit 1\n')
        tool.chmod(0o755)
        done = self.run_in(self.wt, 'bash', '-c', 'source scripts/build_budget.sh && wimm_swift build')
        self.assertEqual(done.returncode, 1, done.stderr)
        self.assertNotIn('has no .build', done.stderr)


class RewriterTests(unittest.TestCase):
    def rewrite(self, data, size):
        rewriter = slot_run.Rewriter({'/s/slots/1', '/private/s/slots/1'}, '/w/tree')
        out = b''.join(rewriter.feed(data[i:i + size]) for i in range(0, len(data), size))
        return out + rewriter.finish()

    def test_paths_are_replaced_whatever_the_chunks(self):
        data = (b'/s/slots/1/a.swift:3: error\nin /private/s/slots/1/b and /s/slots/10/c, '
                b'/s/slots/1-old/d; done in /s/slots/1')
        expected = (b'/w/tree/a.swift:3: error\nin /w/tree/b and /s/slots/10/c, '
                    b'/s/slots/1-old/d; done in /w/tree')
        for size in (1, 2, 3, 7, 16, len(data)):
            self.assertEqual(self.rewrite(data, size), expected, size)

    def test_text_without_paths_is_not_held_back(self):
        rewriter = slot_run.Rewriter({'/s/slots/1'}, '/w/tree')
        self.assertEqual(rewriter.feed(b'Compiling 3 of 7... '), b'Compiling 3 of 7... ')
        self.assertEqual(rewriter.feed(b'see /s/sl'), b'see ')
        self.assertEqual(rewriter.feed(b'ow\n'), b'/s/slow\n')


if __name__ == '__main__':
    unittest.main()
