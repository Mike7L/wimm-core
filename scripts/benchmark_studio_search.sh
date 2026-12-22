#!/bin/bash
set -euo pipefail
# Release, install and iOS builds stay in the main checkout (scripts/slot_run.py).
"$(dirname "$0")/slot_run.sh" --require-main "$0" || exit
cd "$(dirname "$0")/.."
source scripts/build_budget.sh
export WIMM_TEST_MODE=1 TZ=UTC
export WIMM_RUST_ROOT="${WIMM_RUST_ROOT:-$PWD/Rust}"
WIMM_TEST_SEARCH_DYLIB=$(scripts/build_studio_search.sh "$WIMM_RUST_ROOT")
export WIMM_TEST_SEARCH_DYLIB
( cd "$WIMM_RUST_ROOT"; export PATH="$HOME/.cargo/bin:$PATH"; MACOSX_DEPLOYMENT_TARGET=14.0 cargo build --locked --release -j 2 -p wimm-cli )
wimm_swift test -c release --filter 'RustStudioSearchTests.testRustReadsAndDatesShareSearchSnapshot|RustStudioSearchTests.testStudioKeywordSearch|RustStudioSearchTests.testSharedSearchCache|RustStudioSearchTests.testSnapshotsOfTwoCoresStayApart|RustStudioSearchTests.testAFailedLoadSaysWhy|VikContextToolsTests'
export WIMM_BENCH_CLI="$PWD/.build/release/WimmCLI"
python3 - <<'PY'
import re, os, json, statistics, subprocess, tempfile
from pathlib import Path
from datetime import datetime, timedelta

with tempfile.TemporaryDirectory(prefix="studio-recall-") as temp:
    root = Path(temp).resolve()
    directory = root / "Recordings"
    directory.mkdir()
    size = 0
    for i in range(3000):
        dt = datetime(2026, 1, 1) + timedelta(seconds=i)
        text = f"Дневник {i}. " + ("В городе открылся архив. Составили расписание на неделю. " * 40)
        for word, divisor in [("маяк", 7), ("порт журнал", 19), ("парус", 101)]:
            if i % divisor == 0:
                text += word + " "
        path = directory / f"Wimm_{dt:%Y-%m-%d_%H-%M-%S}_{i:08X}.md"
        size += path.write_bytes(text.encode())
    print(f"{i+1} notes, {size/2**20:.1f} MiB", flush=True)
    reference = None
    for engine in ("swift", "rust", "restore"):
        env = dict(os.environ, WIMM_BASE_DIR=str(root), WIMM_BENCH_ENGINE=engine)
        subprocess.run(["xcrun", "xctest", "-XCTest", "WimmStudioTests.RustStudioSearchTests/testSearchBenchmark",
                        ".build/release/WimmStudioTests.xctest"], env=env, check=True)
        report = json.loads((root / (engine + ".json")).read_text())
        if reference is not None and report["results"] != reference:
            raise RuntimeError(f"Different totals or ordered IDs for {engine}")
        reference = report["results"]
        warm = report["warm"]
        print(f'{engine} first={report["first"]:.2f}ms median={statistics.median(warm):.2f}ms '
              f'p95={sorted(warm)[37]:.2f}ms maxRSS={report["rss"]/2**20:.1f}MiB', flush=True)
    binary = Path(os.environ["WIMM_RUST_ROOT"]) / "target/release/wimm"
    env.update(WIMM_MCP_TOOLS="search_notes")
    def check(text, query):
        ids = re.findall(r"^\[([A-F0-9-]{36})\]", text, re.M)
        if [text.split()[0]] + ids != reference[query]:
            raise RuntimeError(f"Different totals or ordered IDs: {query} {text[:120]}")
    for query in reference:
        check(subprocess.check_output([binary, "notes", "search", "--limit", "10", query], env=env, text=True), query)
        request = {"jsonrpc":"2.0","id":1,"method":"tools/call",
                   "params":{"name":"search_notes","arguments":{"query":query,"limit":10}}}
        reply = subprocess.check_output([binary, "mcp"], env=env, input=json.dumps(request)+"\n", text=True)
        check(json.loads(reply)["result"]["content"][0]["text"], query)
    print("Studio Swift/Rust, CLI and MCP agree on totals and first-page IDs.")
PY
