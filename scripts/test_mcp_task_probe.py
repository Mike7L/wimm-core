"""Local stdio contract test. Pass one or more paths to wimm or wimm-cli.
A wimm-cli starts the wimm that WIMM_MCP_RUST names, else the one beside it or installed."""
import json
import os
import subprocess
import sys
import tempfile
from contextlib import contextmanager


@contextmanager
def session(binary, *, private=False, allowed=None, probe=True):
    with tempfile.TemporaryDirectory() as root:
        env = dict(os.environ, WIMM_BASE_DIR=root, WIMM_TEST_MODE="1",
                   WIMM_PRIVATE_MODE=str(int(private)))
        env.pop("WIMM_MCP_TOOLS", None)
        if allowed is not None:
            env["WIMM_MCP_TOOLS"] = allowed
        args = [binary, "mcp"] + (["--task-probe"] if probe else [])
        with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              env=env, text=True) as process:
            def request(method, **params):
                body = dict(jsonrpc="2.0", id=1, method=method, params=params)
                print(json.dumps(body), file=process.stdin, flush=True)
                return json.loads(process.stdout.readline())["result"]

            def call(name, **args):
                return request("tools/call", name=name, arguments=args)

            try:
                request("initialize", protocolVersion="2025-06-18")
                yield {t["name"]: t for t in request("tools/list")["tools"]}, call
            finally:
                process.stdin.close()
                if process.wait(timeout=5):
                    raise RuntimeError(binary)


def check(binary):
    create, read = "create_test_task", "get_test_task"
    with session(binary) as (tools, call):
        assert set(tools) == {create, read}
        assert tools[create]["annotations"]["readOnlyHint"] is False
        assert tools[read]["annotations"]["readOnlyHint"] is True
        assert call("search_notes", query="test")["isError"]
        assert call(create, fixture="ping", text="extra")["isError"]
        assert call(create, fixture="unknown")["isError"]
        receipt = json.loads(call(create, fixture="ping")["content"][0]["text"])
        number = receipt["id"]
        assert 100000 <= number <= 999999 and "code" not in receipt
        result = json.loads(call(read, id=number)["content"][0]["text"])
        assert 1000 <= result["code"] <= 9999
        assert result == dict(receipt, code=result["code"])
        assert result == json.loads(call(read, id=number)["content"][0]["text"])
    with session(binary) as (_, call):
        assert call(read, id=number)["isError"]
    with session(binary, private=True) as (_, call):
        assert call(create, fixture="ping")["isError"]
    with session(binary, allowed=read) as (tools, call):
        assert set(tools) == {read}
        assert call(create, fixture="ping")["isError"]
    with session(binary, probe=False) as (tools, call):
        assert not {create, read}.intersection(tools)
        assert call(create, fixture="ping")["isError"]
    print(binary, "OK", number, result["code"])


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit("Pass a path to wimm or wimm-cli")
    for path in sys.argv[1:]:
        check(path)
