"""`wimm-cli mcp` and the Rust server: it takes a session over and answers
as the Swift one. Pass the paths of wimm-cli and wimm. Uses invented libraries only."""
import fcntl
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
import unicodedata
import zlib
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

PASS = "search_notes,get_note,recent_notes,secretary_review_document,changed_notes,marked_notes"
AGENT = "get_note,get_note_image,request_retranscription,retranscription_queue,mark_notes,document_outline"


class Session:
    def __init__(self, cli, library, rust, tools, **extra):
        """Without `rust` the Swift server answers. "beside": what the installed pair does unasked."""
        env = {k: v for k, v in os.environ.items() if not k.startswith("WIMM_")}
        env.update(WIMM_BASE_DIR=str(library), WIMM_TEST_MODE="1", WIMM_PRIVATE_MODE="0", WIMM_MCP_PAGE_LIMIT="20")
        env.update(extra)
        if rust != "beside":
            env["WIMM_MCP_RUST"] = str(rust or "off")
        if tools:
            env["WIMM_MCP_TOOLS"] = tools
        self.process = subprocess.Popen([cli, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, env=env, text=True)
        self.server = self.request("initialize", protocolVersion="2025-06-18", capabilities={})["serverInfo"]["name"]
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
            # Whole seconds: Swift and Rust round the rest of a file's time differently.
            os.utime(file, (1_762_000_000 + number, 1_762_000_000 + number))


def secretary_session(cli, rust, root):
    """What a run asks; the answers and the lines of its logs."""
    log = root / "AgentState" / "SecretaryReads" / ("rust.jsonl" if rust else "swift.jsonl")
    review = json.dumps(dict(document=(root / "me.md").as_uri(), backup=(root / "before.md").as_uri(), log=log.as_uri() + ".review"))
    session = Session(cli, root, rust, PASS, WIMM_SECRETARY_READ_LOG=str(log), WIMM_SECRETARY_REVIEW=review)
    assert (session.server == "wimm-rust") == bool(rust), session.server
    if rust:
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
    # The moment of the answer is the one thing that may differ.
    return [re.sub(r"(as_of: ).*", r"\1NOW", text) for _, text in answers], logs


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
    log = state / "SecretaryReads" / ("agent-rust.jsonl" if rust else "agent-swift.jsonl")
    log.parent.mkdir(exist_ok=True)
    queue, worker = state / "retranscription-queue.json", state / "retranscription-worker.log"
    queue.unlink(missing_ok=True)
    worker.unlink(missing_ok=True)
    session = Session(cli, root, rust, AGENT, WIMM_SECRETARY_READ_LOG=str(log))
    assert (session.server == "wimm-rust") == bool(rust), session.server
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
    for entry in stored["entries"]:
        # Swift writes a composed letter of a folder as two characters; both read it as the same.
        entry["file"] = unicodedata.normalize("NFC", entry["file"])
        assert re.fullmatch(r"20\d\d-\d\d-\d\dT\d\d:\d\d:\d\dZ", entry.pop("requestedAt")), stored
    receipts = [json.loads(line) for line in Path(f"{log}.visual").read_text(encoding="utf-8").splitlines()]
    assert len(receipts) == len(drawn)
    return drawn, [re.sub(r"20\d\d-\d\d-\d\dT[\d:+Z-]+", "NOW", text) for _, text in asked], stored, receipts


def private_session(cli, rust, root):
    """Private mode leaves the queue, and requests for the model on the Mac."""
    session = Session(cli, root, rust, AGENT + ",search_notes", WIMM_PRIVATE_MODE="1")
    assert (session.server == "wimm-rust") == bool(rust), session.server
    refused = [session.call(name, **arguments) for name, arguments in [
        ("search_notes", dict(query="маяк")), ("get_note", dict(id=RECORDING)), ("get_note_image", dict(id=PHOTO, image_index=1)),
        ("mark_notes", dict(marks=[dict(id=PHOTO, status="noise")])), ("document_outline", {})]]
    assert all(failed and "private mode" in text for failed, text in refused), refused
    answers = [session.call("retranscription_queue"), session.call("request_retranscription", ids=[RECORDING], model="gemini-3-flash-preview"),
               session.call("request_retranscription", ids=[RECORDING, PHOTO], model="parakeet:ultra")]
    assert [failed for failed, _ in answers] == [False, True, False], answers
    assert session.close() == ""
    return [re.sub(r"20\d\d-\d\d-\d\dT[\d:+Z-]+", "NOW", text) for _, text in answers]


def installed_pair(cli, rust, folder, root):
    """`make_cli.sh` puts the two programs side by side: Rust serves unless it is switched off."""
    pair = folder / "installed"
    pair.mkdir()
    own, link = pair / "WimmCLI", folder / "wimm-cli"
    subprocess.check_call(["cp", "-c", cli, str(own)])
    for bundle in Path(cli).parent.glob("*.bundle"):
        (pair / bundle.name).symlink_to(bundle)
    link.symlink_to(own)

    def serves(program, server):
        session = Session(str(program), root, server, None)
        assert session.close() == ""
        return session.server
    swift = serves(own, "beside")
    # The old Mac app is `Wimm`, and most Mac disks take that for `wimm`.
    subprocess.check_call(["cp", "-c", rust, str(pair / "Wimm")])
    assert "wimm-rust" != swift == serves(own, "beside")
    (pair / "Wimm").rename(pair / "wimm")
    assert [serves(own, "beside"), serves(link, "beside"), serves(own, None)] == ["wimm-rust", "wimm-rust", swift]


def shape(tool):
    """What an agent may pass, without the wording."""
    schema = tool["inputSchema"]
    kinds = {name: (value.get("type"), value.get("enum"), value.get("maximum")) for name, value in schema["properties"].items()}
    return kinds, sorted(schema.get("required", []))


def ordinary_session(cli, rust, root):
    """An agent that names no tools: it gets all of them, also those that write."""
    library(root)
    session = Session(cli, root, rust, None, WIMM_MCP_IDLE_RELEASE_SECONDS="0.3")
    assert (session.server == "wimm-rust") == bool(rust), session.server
    note = "Wimm_2026-11-02_10-00-00_AAAAAAA2"
    answers = [session.call("mark_notes", marks=[dict(id=note, status="applied", source="S1", comment="Чай")]),
               session.call("set_pass_boundary", as_of="2026-11-03T10:00:00Z"), session.call("marked_notes")]
    before = set((root / "Recordings").iterdir())
    answers.append(session.call("create_note", title="Маяк", markdown="# Маяк\n\nПокрасить *дверь*.\n"))
    # Swift reads the library again after 5 seconds; Rust has dropped its notes by then.
    time.sleep(6)
    created = re.search(r"^id: (\S+)$", answers[-1][1], re.M).group(1)
    answers.append(session.call("get_note", id=created))
    assert not any(failed for failed, _ in answers) and "Покрасить *дверь*." in answers[-1][1], answers
    assert session.close() == ""
    files = {file.name.split(".", 1)[1]: file.read_text(encoding="utf-8") for file in set((root / "Recordings").iterdir()) - before}
    marks = json.loads((root / "AgentState" / "marks.json").read_text(encoding="utf-8"))
    def same(text):
        """Without the moment, the new note's id and the place of the library."""
        text = text.replace(str(root), "ROOT").replace(created, "ID").replace(created[:8], "ID")
        text = re.sub(r"20\d\d-\d\d-\d\d[T_ ]\d\d[:-]\d\d([:-]\d\d)?(\.\d+)?(Z|[+-]\d\d:\d\d)?", "NOW", text)
        return re.sub(r"[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}|(?<=NOW_)[0-9A-F]{8,32}", "ID", text)
    sidecar = json.loads(files.pop("meta.json"))
    return ({name: shape(tool) for name, tool in session.tools.items()}, [same(text) for _, text in answers],
            {kind: same(text) for kind, text in files.items()}, same(json.dumps(sidecar, sort_keys=True, ensure_ascii=False)),
            same(json.dumps(marks, sort_keys=True, ensure_ascii=False)))


def ordinary_sessions_agree(cli, rust, folder):
    # Two libraries of the same name length, so that nothing shortens one path only.
    with ThreadPoolExecutor(2) as pool:
        swift, own = pool.map(lambda case: ordinary_session(cli, case[0], folder / case[1]), [(None, "plain-1"), (rust, "plain-2")])
    for name, expected, got in zip(["tools", "answers", "files", "sidecar", "marks"], swift, own):
        assert expected == got, f"{name}\nSwift: {expected}\nRust:  {got}"


def agent_sessions_agree(cli, rust, root):
    library(root)
    pictures(root)
    with open(root / "AgentState" / ".retranscription-worker.lock", "w") as lock:
        # Nothing may be transcribed here: a worker that starts finds another one at work.
        fcntl.flock(lock, fcntl.LOCK_EX)
        swift, own = [(*agent_session(cli, server, root), private_session(cli, server, root)) for server in [None, rust]]
        # A session also starts a worker for what is left in the queue, and the last one may come late.
        (root / "AgentState" / "retranscription-queue.json").unlink()
    for number, (expected, got) in enumerate(zip(swift, own)):
        assert expected == got, f"part {number}\nSwift: {str(expected)[:2000]}\nRust:  {str(got)[:2000]}"


def swift_serves(cli, rust, tools, reason, root):
    """The Rust server cannot take this session, so Swift answers it and stderr says why."""
    session = Session(cli, root, rust, tools)
    assert session.server != "wimm-rust", (rust, tools)
    failed, answer = session.call("get_note", id="Wimm_2026-11-01_10-00-00_AAAAAAA1")
    assert not failed, answer
    errors = session.close()
    assert "the Swift server serves" in errors and reason in errors, (rust, tools, errors)


def check(cli, rust):
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder).resolve() / "Библиотека маяка"
        library(root)
        (root / "before.md").write_text("# Дом\n\nСтарое.\n", encoding="utf-8")
        (root / "me.md").write_text("# Дом\n\nНовое.\n", encoding="utf-8")
        with ThreadPoolExecutor(2) as pool:
            swift, own = pool.map(lambda server: secretary_session(cli, server, root), [None, rust])
        for number, (expected, got) in enumerate(zip(swift[0], own[0])):
            assert expected == got, f"answer {number}\nSwift: {expected}\nRust:  {got}"
        assert swift[1] == own[1], f"receipts\nSwift: {swift[1]}\nRust:  {own[1]}"

        agent_sessions_agree(cli, rust, Path(folder).resolve() / "Die Bücher")

        ordinary_sessions_agree(cli, rust, Path(folder).resolve())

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
        cases = [
            (rust, None, "no AgentState", stateless), (rust, "get_note,no_such_tool", "no_such_tool", root), ("/no/such/wimm", PASS, "", root),
            ("wimm", PASS, "not absolute", root), ("/usr/bin/false", PASS, "status 1", root),
            (program("slow", "exec sleep 8"), PASS, "within 5 seconds", root),
            # Leaves a process behind that holds the pipe: the session must not wait for it.
            (program("leaves", "sleep 8 & exit 3"), PASS, "status 3", root), (rust, PASS, "no AgentState", stateless),
        ]
        # At most three at once, so that a busy computer does not make the limits fail.
        with ThreadPoolExecutor(3) as pool:
            list(pool.map(lambda case: swift_serves(cli, *case), cases))
    print("OK")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("Pass the paths of wimm-cli and wimm")
    check(*[str(Path(path).resolve()) for path in sys.argv[1:]])
