"""`wimm-cli mcp` with WIMM_MCP_RUST: the Rust server takes a secretary's session over and answers
as the Swift one. Pass the paths of wimm-cli and wimm. Uses invented libraries only."""
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

PASS = "search_notes,get_note,recent_notes,secretary_review_document,changed_notes,marked_notes"


class Session:
    def __init__(self, cli, library, rust, tools, **extra):
        env = {k: v for k, v in os.environ.items() if not k.startswith("WIMM_")}
        env.update(WIMM_BASE_DIR=str(library), WIMM_TEST_MODE="1", WIMM_PRIVATE_MODE="0", WIMM_MCP_PAGE_LIMIT="20", **extra)
        if rust:
            env["WIMM_MCP_RUST"] = str(rust)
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
        answer = self.request("tools/call", name=name, arguments=arguments)
        return answer.get("isError", False), answer["content"][0]["text"]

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
            (rust, None, "only the tools", root), (rust, PASS + ",mark_notes", "only the tools", root),
            (rust, "get_note,get_note_image", "only the tools", root), ("/no/such/wimm", PASS, "", root),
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
