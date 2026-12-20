#!/usr/bin/env python3
"""Build slots: heavy builds and tests of a worktree run in a fixed, warm checkout.

An agent edits code in its own worktree, which never holds build output. A build or test
command started there runs in one of a few permanent worktrees ("slots", by default
~/Projects/wimm-core-slots/1..2) that keep their .build and Rust/target between runs:

  scripts/slot_run.sh <command...>    run the command where it belongs
  scripts/slot_run.sh --status        who holds which slot, build sizes, free disk
  scripts/slot_run.sh --here          exit 0 if commands of this checkout run in place
  scripts/slot_run.sh --require-main <name>   refuse outside the main checkout
  scripts/slot_run.sh --slots-dir     print the slots folder

In the main checkout, in a slot, outside git and with WIMM_SLOT_MODE=off the command runs as
it is. From any other worktree it takes a free slot, puts a snapshot of the caller's working
copy there (uncommitted and new unignored files included; the caller's branch, index and
files are not touched), runs the command in the same relative folder, prints the slot's
paths as the caller's, keeps the exit code and frees the slot however it ends.

Which checkout is "the caller" is decided by where this file lives, not by the current
folder. Paths of the caller in the command's arguments become the slot's; of the
environment only WIMM_RUST_ROOT and WIMM_SWIFT_ROOT are translated. Ignored files (.env,
node_modules, a generated Wimm.xcodeproj) are not in the snapshot.

Environment:
  WIMM_SLOT_MODE=off       run in place (emergency exit)
  WIMM_RELEASE_HERE=1      let a release/install script run outside the main checkout
  WIMM_SLOTS=2             how many slots may exist
  WIMM_SLOTS_DIR=...       slots folder (default: "<main checkout>-slots")
  WIMM_SLOT_MIN_FREE_GB=6  below this much free disk no further slot is created

The lease is the folder <slots>/.state/slot-N.lease; it holds the holder's pid. A lease
whose process (and the process group of its command) is gone is free. A slot never holds
work of its own, so `git worktree remove --force --force <slot>` is safe while it is free.
Reasons and limits: docs/Local_Build_Budget.md.
"""
import fcntl
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

GIT_ENV = {k: v for k, v in os.environ.items()
           if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_PREFIX", "GIT_COMMON_DIR")}
# Build output must survive `git clean` and stay out of snapshots even in a tree whose
# .gitignore does not list it.
BUILD_DIRS = (".build", "Rust/target", "Packages/WimmCore/.build")
# Git-ignored folders kept by hand in the main checkout that a build needs: the debug
# `wimm-studio` links AppBundle/DevInfo.plist (Package.swift). Copied into the slot on every
# run, so an edit in the main checkout reaches it. Never a folder that holds keys.
LOCAL_DIRS = ("AppBundle",)
SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
KILL_AFTER = 10  # seconds a signalled command gets before SIGKILL


class Fail(Exception):
    pass


class Interrupted(Exception):
    def __init__(self, sig):
        self.sig = sig


def say(text):
    sys.stderr.write(f"slot_run: {text}\n")
    sys.stderr.flush()


def git(*args, cwd, env=None, check=True, text=True):
    try:
        done = subprocess.run(["git", *args], cwd=cwd, env=env or GIT_ENV,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=text)
    except OSError as error:
        raise Fail(f"cannot run git: {error}")
    if check and done.returncode:
        error = done.stderr if text else done.stderr.decode(errors="replace")
        raise Fail(f"git {' '.join(args)} failed in {cwd}: {error.strip()}")
    return done.stdout.strip() if text else done.stdout


def physical(path):
    """The path as `pwd -P` prints it there: scripts compare WIMM_SLOT with exactly that."""
    try:
        here = os.open(".", os.O_RDONLY)
    except OSError:  # the current folder is gone
        return os.path.realpath(path)
    try:
        os.chdir(path)
        return os.getcwd()
    finally:
        os.fchdir(here)
        os.close(here)


def inside(path, root):
    return path == root or path.startswith(root + os.sep)


class Place:
    """Where this copy of the scripts lives: the main checkout, a slot or another worktree."""

    def __init__(self):
        self.root = physical(Path(__file__).resolve().parent.parent)
        self.kind, self.main = "nogit", self.root
        try:
            top, git_dir, common = git("rev-parse", "--show-toplevel", "--git-dir",
                                       "--git-common-dir", cwd=self.root).splitlines()
        except (Fail, ValueError):
            top = None
        # A copy inside some other repository is not a checkout of this project.
        if top and os.path.samefile(top, self.root):
            same = os.path.samefile(os.path.join(self.root, git_dir), os.path.join(self.root, common))
            self.kind = "main" if same else "worktree"
            if not same:
                listed = git("worktree", "list", "--porcelain", cwd=self.root).splitlines()
                self.main = listed[0].split(" ", 1)[1]
        chosen = os.environ.get("WIMM_SLOTS_DIR")
        self.slots = Path(os.path.abspath(chosen) if chosen else self.main.rstrip("/") + "-slots")
        if self.kind == "worktree" and self.slots.is_dir():
            parent = os.path.dirname(self.root)
            if os.path.samefile(parent, self.slots) and os.path.basename(self.root).isdigit():
                self.kind = "slot"
        self.state = self.slots / ".state"

    def runs_here(self):
        env = os.environ
        return (self.kind != "worktree" or env.get("WIMM_SLOT_MODE") == "off"
                or env.get("WIMM_RELEASE_HERE") == "1" or env.get("WIMM_SLOT") == self.root)

    def slot(self, n):
        return self.slots / str(n)


# --- running in place -------------------------------------------------------------------

def executable(command, cwd):
    """`$0` of a script may be a bare name or lack the executable bit."""
    command = list(command)
    first = command[0]
    if os.sep not in first and shutil.which(first) is None and os.path.isfile(os.path.join(cwd, first)):
        first = command[0] = os.path.join(".", first)
    if os.sep in first:
        path = os.path.join(cwd, first)
        if os.path.isfile(path) and not os.access(path, os.X_OK) and first.endswith(".sh"):
            command.insert(0, "bash")
    return command


def run_here(place, command):
    env = dict(os.environ)
    # A script goes on only when WIMM_SLOT names its own checkout. Should the two ever
    # disagree, stop instead of starting it over and over.
    hops = int(env.get("WIMM_SLOT_HOPS", "0")) + 1 if env.get("WIMM_SLOT") == place.root else 0
    if hops > 20:
        raise Fail(f"{command[0]} keeps coming back; its checkout is not {place.root}")
    env["WIMM_SLOT"], env["WIMM_SLOT_HOPS"] = place.root, str(hops)
    command = executable(command, os.getcwd())
    try:
        os.execvpe(command[0], command, env)
    except FileNotFoundError:
        say(f"command not found: {command[0]}")
        return 127
    except OSError as error:
        say(f"cannot run {command[0]}: {error}")
        return 126


# --- leases -----------------------------------------------------------------------------

def boot_id():
    try:
        if sys.platform == "darwin":
            return subprocess.run(["sysctl", "-n", "kern.bootsessionuuid"], capture_output=True,
                                  text=True).stdout.strip()
        return Path("/proc/sys/kernel/random/boot_id").read_text().strip()
    except OSError:
        return ""


def started_at(pid):
    """When the process started, to tell it from a later one with the same pid; "" if unknown."""
    try:
        if sys.platform.startswith("linux"):
            return Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[19]
        # Fixed locale and zone: callers with other LANG/TZ must read the same string.
        env = {"PATH": os.environ.get("PATH", "/bin:/usr/bin"), "LC_ALL": "C", "TZ": "UTC0"}
        return subprocess.run(["ps", "-o", "lstart=", "-p", str(pid)], capture_output=True,
                              text=True, env=env).stdout.strip()
    except (OSError, IndexError):
        return ""


def exists(pid, group=False):
    try:
        (os.killpg if group else os.kill)(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def read_info(path):
    try:
        lines = (path / "info").read_text().splitlines()
    except OSError:
        return {}
    return dict(line.split("=", 1) for line in lines if "=" in line)


def write_info(path, info):
    temp = path / "info.new"
    temp.write_text("".join(f"{key}={str(value).replace(chr(10), ' ')}\n" for key, value in info.items()))
    os.replace(temp, path / "info")


def holder_alive(info):
    """The holder, or anything left of its command, still runs since this boot."""
    try:
        pid, group = int(info.get("pid", 0)), int(info.get("pgid", 0))
    except ValueError:
        return False
    boot = boot_id()
    if boot and info.get("boot") and info["boot"] != boot:
        return False
    if pid and exists(pid):
        before, now = info.get("pid_start", ""), started_at(pid)
        if not before or not now or before == now:
            return True
    return bool(group) and exists(group, group=True)


class Lease:
    def __init__(self, place, n):
        self.n, self.path = n, place.state / f"slot-{n}.lease"
        self.last = place.state / f"slot-{n}.last"
        self.info = {}

    def take(self, place, command):
        self.path.mkdir()
        self.info = {"pid": os.getpid(), "pid_start": started_at(os.getpid()), "pgid": 0,
                     "boot": boot_id(), "started": int(time.time()), "caller": place.root,
                     "cwd": os.getcwd(), "command": " ".join(command)}
        write_info(self.path, self.info)
        self.last.write_text(place.root + "\n")

    def set_group(self, group):
        self.info["pgid"] = group
        write_info(self.path, self.info)

    def release(self):
        try:
            os.utime(self.last)
        except OSError:
            pass
        shutil.rmtree(self.path, ignore_errors=True)


def last_user(lease):
    try:
        return lease.last.read_text().strip(), lease.last.stat().st_mtime
    except OSError:
        return "", 0.0


def free_gb(path):
    while not path.exists():
        path = path.parent
    return shutil.disk_usage(path).free / 2**30


def pick(place, count):
    """Under the state lock: a lease to take, or who holds the slots."""
    free, busy = [], []
    for n in range(1, count + 1):
        lease = Lease(place, n)
        if lease.path.exists():
            info = read_info(lease.path)
            try:
                young = time.time() - lease.path.stat().st_mtime < 30
            except FileNotFoundError:  # released just now
                young = False
            # A lease without its info is being written right now.
            if holder_alive(info) or (not info and young):
                busy.append((n, info))
                continue
            shutil.rmtree(lease.path, ignore_errors=True)
        free.append(lease)
    made = [lease for lease in free if (place.slot(lease.n) / ".git").exists()]
    mine = [lease for lease in made if last_user(lease)[0] == place.root]
    if mine:
        return mine[0], busy, ""
    if made:
        # A warm slot of another worktree rebuilds only what differs; a new slot starts cold.
        return min(made, key=lambda lease: last_user(lease)[1]), busy, ""
    if not free:
        return None, busy, ""
    least = float(os.environ.get("WIMM_SLOT_MIN_FREE_GB", "6"))
    if busy and free_gb(place.slots) < least:
        return None, busy, f"only {free_gb(place.slots):.0f} GB of disk free: no further slot is created"
    return free[0], busy, ""


def describe(n, info):
    if not info:
        return f"slot {n}: being taken"
    minutes = max(0, int(time.time()) - int(info.get("started", "0") or 0)) // 60
    return (f"slot {n}: {info.get('caller', '?')}, pid {info.get('pid', '?')}, "
            f"{minutes} min: {info.get('command', '')[:120]}")


def acquire(place, command):
    try:
        count = int(os.environ.get("WIMM_SLOTS", "2"))
    except ValueError:
        count = 0
    if count < 1:
        raise Fail("WIMM_SLOTS must be a positive integer")
    poll = float(os.environ.get("WIMM_SLOT_POLL", "2"))
    place.state.mkdir(parents=True, exist_ok=True)
    told = 0.0
    while True:
        with open(place.state / "lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            lease, busy, reason = pick(place, count)
            if lease:
                lease.take(place, command)
                return lease
        if time.time() - told >= 120:
            told = time.time()
            say("waiting for a free build slot" + (f" ({reason})" if reason else "") + ":\n"
                + "\n".join("  " + describe(n, info) for n, info in busy))
        time.sleep(poll)


# --- the slot's working copy ------------------------------------------------------------

def excluded():
    return [f":(exclude){name}" for name in BUILD_DIRS]


def snapshot(root):
    """A commit of the caller's working copy, made through a private index."""
    head = git("rev-parse", "HEAD", cwd=root)
    index = os.path.join(root, git("rev-parse", "--git-path", "index", cwd=root))
    folder = tempfile.mkdtemp(prefix="wimm-slot-index.")
    try:
        env = dict(GIT_ENV, GIT_INDEX_FILE=os.path.join(folder, "index"),
                   GIT_AUTHOR_NAME="slot_run", GIT_AUTHOR_EMAIL="slot_run@localhost",
                   GIT_COMMITTER_NAME="slot_run", GIT_COMMITTER_EMAIL="slot_run@localhost")
        if os.path.exists(index):
            shutil.copyfile(index, env["GIT_INDEX_FILE"])
        git("add", "-A", "--", ".", *excluded(), cwd=root, env=env)
        tree = git("write-tree", cwd=root, env=env)
        if tree == git("rev-parse", "HEAD^{tree}", cwd=root):
            return head
        return git("commit-tree", tree, "-p", head, "-m", f"slot_run snapshot of {root}", cwd=root, env=env)
    finally:
        shutil.rmtree(folder, ignore_errors=True)


def seed_rust(place, slot):
    """A new slot starts from an APFS clone of the main checkout's Rust output."""
    source, target = Path(place.main) / "Rust/target", slot / "Rust/target"
    if sys.platform != "darwin" or target.exists() or not source.is_dir() or not target.parent.is_dir():
        return
    if source.stat().st_dev != target.parent.stat().st_dev:
        return  # another volume: that would be a real copy
    temp = slot / "Rust/target.seeding"
    shutil.rmtree(temp, ignore_errors=True)
    try:
        temp.mkdir()
        for entry in source.iterdir():
            if entry.name != "release":  # slots build debug only
                subprocess.run(["cp", "-c", "-R", str(entry), str(temp / entry.name)], check=True,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        os.rename(temp, target)
        say(f"slot {slot.name}: Rust/target cloned from the main checkout")
    except (OSError, subprocess.CalledProcessError):
        shutil.rmtree(temp, ignore_errors=True)


def copy_local_dirs(place, slot):
    for name in LOCAL_DIRS:
        source, target = Path(place.main) / name, slot / name
        if not source.is_dir():
            say(f"warning: {name}/ is missing in the main checkout ({place.main}); "
                f"a build that needs it fails in the slot")
            continue
        temp = slot / f"{name}.copying"
        shutil.rmtree(temp, ignore_errors=True)
        shutil.copytree(source, temp, symlinks=True)
        shutil.rmtree(target, ignore_errors=True)
        os.rename(temp, target)


def clear_git_locks(place, slot):
    """Locks a killed git left in the slot. Under the lease no other git works there."""
    git("worktree", "unlock", str(slot), cwd=place.main, check=False)
    folder = git("rev-parse", "--absolute-git-dir", cwd=slot, check=False)
    for name in ("index.lock", "HEAD.lock"):
        if folder and os.path.exists(os.path.join(folder, name)):
            os.unlink(os.path.join(folder, name))


def recreate(place, slot, commit):
    """A slot git cannot check out is made again; its build output is kept."""
    keep = place.state / f"keep-{slot.name}"
    shutil.rmtree(keep, ignore_errors=True)
    keep.mkdir(parents=True)
    for name in BUILD_DIRS:
        if (slot / name).exists():
            (keep / name).parent.mkdir(parents=True, exist_ok=True)
            os.rename(slot / name, keep / name)
    git("worktree", "remove", "--force", "--force", str(slot), cwd=place.main, check=False)
    shutil.rmtree(slot, ignore_errors=True)
    git("worktree", "prune", cwd=place.main, check=False)
    git("worktree", "add", "--force", "--force", "--detach", str(slot), commit, cwd=place.main)
    for name in BUILD_DIRS:
        if (keep / name).exists():
            (slot / name).parent.mkdir(parents=True, exist_ok=True)
            os.rename(keep / name, slot / name)
    shutil.rmtree(keep, ignore_errors=True)
    say(f"build slot {slot.name} was broken and is made again; its build output is kept")


def prepare(place, lease, commit):
    slot = place.slot(lease.n)
    created = False
    if (slot / ".git").exists():
        clear_git_locks(place, slot)
        try:
            git("checkout", "--quiet", "--detach", "--force", commit, cwd=slot)
        except Fail:
            recreate(place, slot, commit)
    else:
        if slot.exists() and any(slot.iterdir()):
            # What an interrupted creation left has no build output and nothing of its own.
            if any((slot / name).exists() for name in BUILD_DIRS):
                raise Fail(f"{slot} holds build output but is not a worktree; remove it")
            shutil.rmtree(slot)
        # Twice: a creation killed half-way leaves the worktree registered and locked.
        git("worktree", "add", "--force", "--force", "--detach", str(slot), commit, cwd=place.main)
        created = True
        say(f"created build slot {lease.n} at {slot}; the first Swift build in it is cold")
    git("clean", "-fdq", *(arg for name in BUILD_DIRS for arg in ("-e", "/" + name)), cwd=slot)
    # Every snapshot would otherwise stay reachable from the slot's reflog for months.
    log = Path(os.path.join(slot, git("rev-parse", "--git-dir", cwd=slot))) / "logs/HEAD"
    if log.exists():
        log.unlink()
    # WimmCore's tests run from the root build; a second graph here is 1.7 GB.
    shutil.rmtree(slot / "Packages/WimmCore/.build", ignore_errors=True)
    copy_local_dirs(place, slot)
    # Only now: every source file of a new slot is newer than the clone, so cargo reuses
    # the dependencies and rebuilds the project's own crates. In an older slot unchanged
    # sources keep old times and cargo would take the main checkout's crates as fresh.
    if created:
        seed_rust(place, slot)
    return physical(slot)


# --- the command ------------------------------------------------------------------------

def swap(text, old, new):
    return re.sub(re.escape(old) + r"(?![\w-])", lambda _: new, text)


class Rewriter:
    """Replaces the slot's paths with the caller's in a stream cut into arbitrary chunks."""

    def __init__(self, needles, replacement):
        self.needles = sorted({n.encode() for n in needles if n}, key=len, reverse=True)
        self.replacement = replacement.encode()
        self.pattern = re.compile(b"(?:" + b"|".join(map(re.escape, self.needles)) + rb")(?![\w-])")
        self.held = b""

    def feed(self, chunk):
        data = self.held + chunk
        cut = len(data)
        # Hold back a tail that may be the start of a path, or a whole path whose next
        # character is not known yet.
        for needle in self.needles:
            for size in range(min(len(data), len(needle)), 0, -1):
                if data.endswith(needle[:size]):
                    cut = min(cut, len(data) - size)
                    break
        self.held = data[cut:]
        return self.pattern.sub(lambda _: self.replacement, data[:cut])

    def finish(self):
        data, self.held = self.held, b""
        return self.pattern.sub(lambda _: self.replacement, data)


def pump(pipe, target, rewriter):
    source = pipe.fileno()

    def write(data):
        while data:
            data = data[os.write(target, data):]
    try:
        while True:
            chunk = os.read(source, 65536)
            if not chunk:
                break
            write(rewriter.feed(chunk))
        write(rewriter.finish())
    except OSError:
        pass  # our reader is gone; closing the pipe lets the command see that
    finally:
        pipe.close()


def run_command(place, slot, command, keep_cwd, lease, signals):
    caller = place.root
    cwd = os.getcwd()
    run_dir = cwd
    if not keep_cwd and inside(cwd, caller):
        run_dir = slot + cwd[len(caller):]
        os.makedirs(run_dir, exist_ok=True)  # an empty or ignored folder is not in the snapshot
    command = list(command)
    if os.sep not in command[0] and shutil.which(command[0]) is None and os.path.isfile(command[0]):
        command[0] = os.path.join(".", command[0])
    if os.sep in command[0]:
        folder, name = os.path.split(os.path.join(cwd, command[0]))
        command[0] = os.path.join(physical(folder) if os.path.isdir(folder) else folder, name)
    # With --keep-cwd the command works on the caller's files: only the program moves.
    for i in range(len(command) if not keep_cwd else 1):
        command[i] = swap(command[i], caller, slot)
    command = executable(command, run_dir)
    env = dict(os.environ, WIMM_SLOT=slot, WIMM_SLOT_CALLER=caller, PWD=run_dir)
    env.pop("WIMM_SLOT_HOPS", None)
    for name in ("WIMM_RUST_ROOT", "WIMM_SWIFT_ROOT"):
        if name in env:
            env[name] = swap(env[name], caller, slot)

    # Away from a terminal the command gets its own process group: a signal for us then
    # reaches everything it started, and what outlives us still holds the lease.
    grouped = not (sys.stdin is not None and sys.stdin.isatty())
    options = {}
    if grouped:
        options = {"process_group": 0} if sys.version_info >= (3, 11) else {"preexec_fn": os.setpgrp}
    try:
        child = subprocess.Popen(command, cwd=run_dir, env=env, stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, **options)
    except FileNotFoundError:
        say(f"command not found: {command[0]}")
        return 127
    except OSError as error:
        say(f"cannot run {command[0]}: {error}")
        return 126
    if grouped:
        lease.set_group(child.pid)
    signals.started(child, grouped)
    needles = {slot, str(place.slot(lease.n)), os.path.realpath(slot)}
    pumps = [threading.Thread(target=pump, daemon=True,
                              args=(pipe, out, Rewriter(needles, caller)))
             for pipe, out in ((child.stdout, 1), (child.stderr, 2))]
    for thread in pumps:
        thread.start()
    while True:
        try:
            code = child.wait(timeout=0.5)
            break
        except subprocess.TimeoutExpired:
            if signals.at and time.time() - signals.at > KILL_AFTER:
                signals.send(signal.SIGKILL)
    for thread in pumps:
        thread.join(2)
    if grouped and any(thread.is_alive() for thread in pumps):
        signals.send(signal.SIGTERM)  # something the command left behind keeps the pipes open
        for thread in pumps:
            thread.join(2)
    signals.child = None
    return 128 - code if code < 0 else code


class Signals:
    """Before a slot is held a signal unwinds us at once. While one is held it waits for the
    git call under way (a killed git leaves index.lock in the slot) or goes to the command."""

    def __init__(self):
        self.child, self.grouped, self.got, self.at = None, False, 0, 0.0
        self.holding = False
        for sig in SIGNALS:
            signal.signal(sig, self.handle)

    def send(self, sig):
        try:
            if self.grouped:
                os.killpg(self.child.pid, sig)
            else:
                self.child.send_signal(sig)
        except (OSError, AttributeError):
            pass

    def handle(self, sig, _frame):
        self.got = self.got or sig
        if self.child is not None:
            self.at = self.at or time.time()
            self.send(sig)
        elif not self.holding:
            raise Interrupted(sig)

    def started(self, child, grouped):
        """A signal that came while the command was being started goes to it now."""
        self.child, self.grouped = child, grouped
        if self.got:
            self.at = self.at or time.time()
            self.send(self.got)


def report_changes(place, slot):
    """What the command changed in the slot does not travel back; say so, keep it as a patch."""
    patch = Path(os.path.join(place.root, git("rev-parse", "--git-dir", cwd=place.root))) / "wimm-slot-changes.patch"
    if patch.exists():
        patch.unlink()
    git("add", "-A", "--", ".", *excluded(), cwd=slot, check=False)
    names = git("diff", "--cached", "--name-status", "HEAD", cwd=slot, check=False)
    if not names:
        return
    patch.write_bytes(git("diff", "--cached", "--binary", "HEAD", cwd=slot, check=False, text=False))
    say(f"the command changed files in the build slot; they were NOT copied back to {place.root}:\n"
        + "\n".join("  " + line for line in names.splitlines())
        + f"\n  to take them: git apply '{patch}'")


def share_dependencies(slot, signals):
    """The slot's unzipped binary dependencies share blocks with another checkout's copy."""
    script = Path(slot) / "scripts/dedupe_build_deps.py"
    if sys.platform != "darwin" or not (Path(slot) / ".build/artifacts").is_dir() or not script.exists():
        return
    try:
        helper = subprocess.Popen([sys.executable, str(script), "--apply", "--only", slot],
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except OSError:
        return
    signals.started(helper, False)  # a signal now stops it rather than waiting for it
    try:
        helper.wait(timeout=300)
    except subprocess.TimeoutExpired:
        helper.kill()
        helper.wait()
    signals.child = None


def run_in_slot(place, command, keep_cwd):
    signals = Signals()
    lease = None
    try:
        commit = snapshot(place.root)
        lease = acquire(place, command)
        signals.holding = True
        slot = prepare(place, lease, commit)
        if signals.got:
            return 128 + signals.got
        say(f"build slot {lease.n} runs this for {place.root}")
        code = run_command(place, slot, command, keep_cwd, lease, signals)
        report_changes(place, slot)
        if not signals.got:
            share_dependencies(slot, signals)
    except Interrupted as stop:
        return 128 + stop.sig
    finally:
        # Nothing may interrupt giving the slot back.
        for sig in SIGNALS:
            signal.signal(sig, signal.SIG_IGN)
        if lease:
            lease.release()
    return 128 + signals.got if signals.got else code


# --- status -----------------------------------------------------------------------------

def size(path):
    if not path.is_dir():
        return ""
    out = subprocess.run(["du", "-sk", str(path)], capture_output=True, text=True).stdout.split()
    return f"{int(out[0]) / 2**20:.1f} GB" if out else ""


def status(place):
    count = int(os.environ.get("WIMM_SLOTS", "2"))
    print(f"Build slots in {place.slots} (up to {count})")
    numbers = set(range(1, count + 1))
    if place.slots.is_dir():
        numbers |= {int(p.name) for p in place.slots.iterdir() if p.name.isdigit()}
    for n in sorted(numbers):
        lease, slot = Lease(place, n), place.slot(n)
        info = read_info(lease.path) if lease.path.exists() else None
        if info is not None and (holder_alive(info) or not info):
            print("  busy  " + describe(n, info))
        elif not (slot / ".git").exists():
            print(f"  free  slot {n}: not created yet")
        else:
            user, when = last_user(lease)
            ago = f", {int(time.time() - when) // 60} min ago" if when else ""
            print(f"  free  slot {n}: last used by {user or 'nobody'}{ago}"
                  + (" (stale lease of a dead process)" if info else ""))
        sizes = [f"{name} {size(slot / name)}" for name in BUILD_DIRS if (slot / name).is_dir()]
        if sizes:
            print("        " + ", ".join(sizes) + " (du; clones count in full)")
    print(f"Free disk: {free_gb(place.slots):.1f} GB")
    return 0


def require_main(place, name):
    if place.kind in ("main", "nogit") or os.environ.get("WIMM_RELEASE_HERE") == "1":
        return 0
    sys.stderr.write(
        f"{name}: release, install and iOS builds run only in the main checkout\n"
        f"  ({place.main}), and this is {place.root}.\n"
        "  Tests and debug builds started here go to a build slot by themselves\n"
        "  (scripts/test_wimm_fast.sh, wimm_swift, scripts/slot_run.sh <command>).\n"
        "  WIMM_RELEASE_HERE=1 runs it here anyway.\n")
    return 3


def main(argv):
    place = Place()
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__.strip())
        return 0 if argv else 2
    if argv[0] == "--status":
        return status(place)
    if argv[0] == "--slots-dir":
        print(place.slots)
        return 0
    if argv[0] == "--here":
        return 0 if place.runs_here() else 1
    if argv[0] == "--require-main":
        return require_main(place, os.path.basename(argv[1]) if len(argv) > 1 else "this script")
    keep_cwd = argv[0] == "--keep-cwd"
    command = argv[1:] if keep_cwd else argv
    if not command or command[0].startswith("--"):
        raise Fail(f"unknown option or no command: {' '.join(argv)}")
    if place.runs_here():
        return run_here(place, command)
    return run_in_slot(place, command, keep_cwd)


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Fail as failure:
        say(str(failure))
        sys.exit(2)
