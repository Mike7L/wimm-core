"""`wimm-cli mcp` becomes the Rust server, which calls back wimm-cli for pictures, settings and
the transcription worker. Pass the paths of wimm-cli and wimm. Uses invented libraries only.
What the tools answer is compared with Swift's frozen answers in Rust/crates/wimm-core/tests."""
import fcntl
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
import zlib
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

PASS = "search_notes,get_note,recent_notes,secretary_review_document,changed_notes,marked_notes"
AGENT = "get_note,get_note_image,request_retranscription,retranscription_queue,mark_notes,document_outline"


def environment(library, rust, tools, **extra):
    """Without `rust` the CLI looks for the server itself."""
    env = {k: v for k, v in os.environ.items() if not k.startswith("WIMM_")}
    env.update(WIMM_BASE_DIR=str(library), WIMM_TEST_MODE="1", WIMM_PRIVATE_MODE="0", WIMM_MCP_PAGE_LIMIT="20")
    env.update(extra)
    if rust:
        env["WIMM_MCP_RUST"] = str(rust)
    if tools:
        env["WIMM_MCP_TOOLS"] = tools
    return env


class Session:
    def __init__(self, cli, library, rust, tools, **extra):
        self.process = subprocess.Popen([cli, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, env=environment(library, rust, tools, **extra), text=True)
        server = self.request("initialize", protocolVersion="2025-06-18", capabilities={})["serverInfo"]["name"]
        assert server == "wimm-rust", server
        self.tools = {tool["name"]: tool for tool in self.request("tools/list")["tools"]}

    def request(self, method, **params):
        print(json.dumps(dict(jsonrpc="2.0", id=1, method=method, params=params)), file=self.process.stdin, flush=True)
        return json.loads(self.process.stdout.readline())["result"]

    def call(self, name, **arguments):
        failed, content = self.content(name, **arguments)
        return failed, content[0]["text"]

    def content(self, name, **arguments):
        answer = self.request("tools/call", name=name, arguments=arguments)
        return answer.get("isError", False), answer["content"]

    def close(self):
        """Ends the session as a client does and returns what stderr said."""
        self.process.stdin.close()
        errors = self.process.stderr.read()
        assert self.process.wait(timeout=15) == 0, errors
        return errors


def library(root):
    recordings = root / "Recordings"
    recordings.mkdir(parents=True)
    (root / "AgentState").mkdir()
    for number, text in enumerate(["Маяк покрасили в красный.", "Чай заварили в среду.", "Маяк видно с причала."], 1):
        name = f"Wimm_2026-11-0{number}_10-00-00_AAAAAAA{number}"
        for suffix, content in [(".txt", text), (".meta.json", "{}")]:
            file = recordings / f"{name}{suffix}"
            file.write_text(content, encoding="utf-8")
            os.utime(file, (1_762_000_000 + number, 1_762_000_000 + number))


def secretary_session(cli, rust, root):
    """What a secretary's run asks, and the logs it leaves."""
    log = root / "AgentState" / "SecretaryReads" / "run.jsonl"
    review = json.dumps(dict(document=(root / "me.md").as_uri(), backup=(root / "before.md").as_uri(), log=log.as_uri() + ".review"))
    session = Session(cli, root, rust, PASS, WIMM_SECRETARY_READ_LOG=str(log), WIMM_SECRETARY_REVIEW=review)
    # The same process: what the agent stops or waits for is the server itself.
    running = subprocess.check_output(["ps", "-p", str(session.process.pid), "-o", "comm="], text=True).strip()
    assert Path(running).name == Path(rust).name, running
    assert set(session.tools) == set(PASS.split(","))
    for name in ["search_notes", "recent_notes", "changed_notes", "marked_notes"]:
        assert session.tools[name]["inputSchema"]["properties"]["limit"]["maximum"] == 20, name
    answers = [session.call("search_notes", query="маяк")]
    ids = re.findall(r"\[([0-9A-F]{8})", answers[0][1])
    assert len(ids) == 2, answers[0][1]
    answers += [session.call("get_note", id=ids[0], full=True), session.call("recent_notes", since="2026-11-01"),
                session.call("changed_notes", since="2026-11-01", order="oldest", skip_unchanged_marked=True),
                session.call("marked_notes"), session.call("secretary_review_document", page=0)]
    assert not any(error for error, _ in answers), answers
    assert session.call("request_retranscription", ids=ids)[0] and session.call("mark_notes", ids=ids)[0]
    assert session.close() == ""
    logs = [[json.loads(line) for line in Path(f"{log}{suffix}").read_text(encoding="utf-8").splitlines()]
            for suffix in ["", ".queue", ".review"]]
    assert all(logs), logs


def png(width, height):
    """A picture whose every corner has another colour."""
    rows = b"".join(b"\0" + b"".join(bytes([x * 255 // width, y * 255 // height, 90]) for x in range(width)) for y in range(height))
    def chunk(kind, data):
        return len(data).to_bytes(4, "big") + kind + data + zlib.crc32(kind + data).to_bytes(4, "big")
    header = width.to_bytes(4, "big") + height.to_bytes(4, "big") + bytes([8, 2, 0, 0, 0])
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")


def pdf():
    """Two pages with a rectangle in another place."""
    parts = ["<</Type/Catalog/Pages 2 0 R>>", "<</Type/Pages/Kids[3 0 R 4 0 R]/Count 2>>"]
    parts += [f"<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 100]/Contents {number} 0 R>>" for number in [5, 6]]
    parts += [f"<</Length {len(draw)}>>stream\n{draw}\nendstream" for draw in ["1 0 0 rg 10 10 50 50 re f", "0 0 1 rg 90 20 80 70 re f"]]
    text, places = "%PDF-1.4\n", []
    for number, part in enumerate(parts, 1):
        places.append(len(text))
        text += f"{number} 0 obj{part}endobj\n"
    table = "".join(f"{place:010} 00000 n \n" for place in places)
    return f"{text}xref\n0 7\n0000000000 65535 f \n{table}trailer<</Size 7/Root 1 0 R>>\nstartxref\n{len(text)}\n%%EOF\n".encode()


RECORDING, PHOTO, PAPER = [f"Wimm_2026-11-1{number}_10-00-00_BBBBBBB{number}" for number in range(3)]


def pictures(root):
    recordings = root / "Recordings"
    for name, content in [(f"{RECORDING}.m4a", b"no sound"), (f"{RECORDING}_screen2.png", png(40, 30)),
                          (f"{RECORDING}_screen1.png", png(1700, 20)), (f"{PHOTO}.png", png(30, 40)), (f"{PAPER}.pdf", pdf())]:
        (recordings / name).write_bytes(content)


def agent_session(cli, rust, root):
    """Pictures and requests for a new transcription. The caller holds the worker's lock."""
    state = root / "AgentState"
    log = state / "SecretaryReads" / "agent.jsonl"
    log.parent.mkdir(exist_ok=True)
    queue, worker = state / "retranscription-queue.json", state / "retranscription-worker.log"
    session = Session(cli, root, rust, AGENT, WIMM_SECRETARY_READ_LOG=str(log))
    assert set(session.tools) == set(AGENT.split(",")), session.tools
    drawn = [session.content("get_note_image", id=note, image_index=index, **more) for note, index, more in [
        (RECORDING, 1, {}), (RECORDING, 2, {}), (PHOTO, 1, dict(crop=dict(x=0, y=0.5, width=0.5, height=0.5))),
        (PAPER, 1, {}), (PAPER, 1, dict(page=2, crop=dict(x=0.25, y=0, width=0.75, height=1)))]]
    for failed, content in drawn:
        assert not failed and [part["type"] for part in content] == ["text", "image"], content
    assert len({content[1]["data"] for _, content in drawn}) == len(drawn)
    for wrong in [dict(id=RECORDING, image_index=3), dict(id=PAPER, image_index=1, page=3), dict(id=PHOTO, image_index=1, page=2),
                  dict(id="Wimm_2026-11-01_10-00-00_AAAAAAA1", image_index=1),
                  dict(id=PHOTO, image_index=1, crop=dict(x=0.5, y=0, width=0.6, height=1))]:
        assert session.call("get_note_image", **wrong)[0], wrong
    # Only Swift knows the document open in Studio, and in a test there is none.
    failed, document = session.call("document_outline")
    assert failed and "No personal document" in document and "did not answer" not in document, document
    asked = [session.call("request_retranscription", ids=[RECORDING, PHOTO, "nope"], reason="Маяк гудел"),
             session.call("request_retranscription", ids=RECORDING, model="parakeet:ultra", analyze=True),
             session.call("retranscription_queue")]
    assert not any(failed for failed, _ in asked), asked
    assert asked[0][1].startswith("1 of 3 queued with "), asked[0][1]
    limit = time.monotonic() + 30
    while not (worker.exists() and "Another retranscription worker is running." in worker.read_text(encoding="utf-8")):
        assert time.monotonic() < limit, "no worker started"
        time.sleep(0.1)
    assert session.close() == ""
    stored = json.loads(queue.read_text(encoding="utf-8"))
    assert len(stored["entries"]) == 1, stored
    for entry in stored["entries"]:
        assert re.fullmatch(r"20\d\d-\d\d-\d\dT\d\d:\d\d:\d\dZ", entry.pop("requestedAt")), stored
    receipts = [json.loads(line) for line in Path(f"{log}.visual").read_text(encoding="utf-8").splitlines()]
    assert len(receipts) == len(drawn)


def private_session(cli, rust, root):
    """Private mode leaves the queue, and requests for the model on the Mac."""
    session = Session(cli, root, rust, AGENT + ",search_notes", WIMM_PRIVATE_MODE="1")
    refused = [session.call(name, **arguments) for name, arguments in [
        ("search_notes", dict(query="маяк")), ("get_note", dict(id=RECORDING)), ("get_note_image", dict(id=PHOTO, image_index=1)),
        ("mark_notes", dict(marks=[dict(id=PHOTO, status="noise")])), ("document_outline", {})]]
    assert all(failed and "private mode" in text for failed, text in refused), refused
    answers = [session.call("retranscription_queue"), session.call("request_retranscription", ids=[RECORDING], model="gemini-3-flash-preview"),
               session.call("request_retranscription", ids=[RECORDING, PHOTO], model="parakeet:ultra")]
    assert [failed for failed, _ in answers] == [False, True, False], answers
    assert session.close() == ""


def installed_pair(cli, rust, folder, root):
    """`make_cli.sh` puts the two programs side by side. A build without its own takes the installed one."""
    home, pair = folder / "home", folder / "installed"
    pair.mkdir()
    home.mkdir()
    own, link = pair / "WimmCLI", folder / "wimm-cli"
    subprocess.check_call(["cp", "-c", cli, str(own)])
    for bundle in Path(cli).parent.glob("*.bundle"):
        (pair / bundle.name).symlink_to(bundle)
    link.symlink_to(own)
    alone = dict(CFFIXED_USER_HOME=str(home))

    refuses(own, None, None, "not installed", root, **alone)
    # The old Mac app is `Wimm`, and most Mac disks take that for `wimm`.
    subprocess.check_call(["cp", "-c", rust, str(pair / "Wimm")])
    refuses(own, None, None, "not installed", root, **alone)
    (pair / "Wimm").rename(pair / "wimm")
    for program in [own, link]:
        assert Session(str(program), root, None, None, **alone).close() == ""
    installed = home / ".local" / "share" / "wimm"
    installed.mkdir(parents=True)
    (pair / "wimm").rename(installed / "wimm")
    assert Session(str(own), root, None, None, **alone).close() == ""


def ordinary_session(cli, rust, root):
    """An agent that names no tools: it gets all of them, also those that write."""
    library(root)
    session = Session(cli, root, rust, None, WIMM_MCP_IDLE_RELEASE_SECONDS="0.3")
    assert {"mark_notes", "create_note", "request_retranscription", "document_outline"} <= set(session.tools)
    assert "secretary_review_document" not in session.tools
    note = "Wimm_2026-11-02_10-00-00_AAAAAAA2"
    answers = [session.call("mark_notes", marks=[dict(id=note, status="applied", source="S1", comment="Чай")]),
               session.call("set_pass_boundary", as_of="2026-11-03T10:00:00Z"), session.call("marked_notes")]
    before = set((root / "Recordings").iterdir())
    answers.append(session.call("create_note", title="Маяк", markdown="# Маяк\n\nПокрасить *дверь*.\n"))
    # By then the server has dropped its notes.
    time.sleep(1)
    created = re.search(r"^id: (\S+)$", answers[-1][1], re.M).group(1)
    answers.append(session.call("get_note", id=created))
    assert not any(failed for failed, _ in answers) and "Покрасить *дверь*." in answers[-1][1], answers
    assert session.close() == ""
    created = set((root / "Recordings").iterdir()) - before
    assert sorted(file.name.split(".", 1)[1] for file in created) == ["md", "meta.json"], created
    marks = (root / "AgentState" / "marks.json").read_text(encoding="utf-8")
    assert note in marks and "2026-11-03T10:00:00Z" in marks, marks


def agent_sessions(cli, rust, root):
    library(root)
    pictures(root)
    with open(root / "AgentState" / ".retranscription-worker.lock", "w") as lock:
        # Nothing may be transcribed here: a worker that starts finds another one at work.
        fcntl.flock(lock, fcntl.LOCK_EX)
        agent_session(cli, rust, root)
        private_session(cli, rust, root)
        # A session also starts a worker for what is left in the queue, and the last one may come late.
        (root / "AgentState" / "retranscription-queue.json").unlink()


def refuses(cli, rust, tools, reason, root, **extra):
    """No session: stderr says why, and stdout stays empty."""
    ended = subprocess.run([str(cli), "mcp"], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30,
                           env=environment(root, rust, tools, **extra))
    assert ended.returncode == 1 and ended.stdout == "" and reason in ended.stderr, (rust, tools, ended)


def check(cli, rust):
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder).resolve() / "Библиотека маяка"
        library(root)
        (root / "before.md").write_text("# Дом\n\nСтарое.\n", encoding="utf-8")
        (root / "me.md").write_text("# Дом\n\nНовое.\n", encoding="utf-8")
        secretary_session(cli, rust, root)
        agent_sessions(cli, rust, Path(folder).resolve() / "Die Bücher")
        ordinary_session(cli, rust, Path(folder).resolve() / "plain")
        installed_pair(cli, rust, Path(folder).resolve(), root)

        stopped = Session(cli, root, rust, PASS)
        stopped.process.send_signal(signal.SIGTERM)
        assert stopped.process.wait(timeout=5) == -signal.SIGTERM

        def program(name, script):
            file = Path(folder) / name
            file.write_text(f"#!/bin/sh\n{script}\n")
            file.chmod(0o755)
            return file

        stateless = Path(folder).resolve() / "without-state"
        library(stateless)
        (stateless / "AgentState").rmdir()
        # A new library gets the folder the server needs.
        assert Session(cli, stateless, rust, PASS).close() == "" and (stateless / "AgentState").is_dir()
        missing = Path(folder).resolve() / "missing"
        refuses(cli, rust, PASS, "does not exist", missing)
        assert not missing.exists()
        cases = [
            (rust, "get_note,no_such_tool", "no_such_tool", root), ("/no/such/wimm", PASS, "/no/such/wimm", root),
            ("off", PASS, "no Swift server", root), ("wimm", PASS, "not an absolute path", root), ("/usr/bin/false", PASS, "status 1", root),
            (program("slow", "exec sleep 8"), PASS, "within 5 seconds", root),
            # Leaves a process behind that holds the pipe: the session must not wait for it.
            (program("leaves", "sleep 8 & exit 3"), PASS, "status 3", root),
        ]
        # At most three at once, so that a busy computer does not make the limits fail.
        with ThreadPoolExecutor(3) as pool:
            list(pool.map(lambda case: refuses(cli, *case), cases))
    print("OK")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("Pass the paths of wimm-cli and wimm")
    check(*[str(Path(path).resolve()) for path in sys.argv[1:]])
