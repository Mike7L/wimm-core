# Wimm Worker

Studio starts one Unix child with the path to its private history.sqlite3.
The worker owns the exclusive SQLite connection. The schema and payloads
remain compatible with Studio's version 1 journal. The sibling history.json
is imported once, transactionally. This crate has no Wimm library dependency.

## Pipe protocol v1

One UTF-8 JSON object per line. Only protocol events go to stdout.
Startup emits history rows oldest first and a ready event with version 1.
Studio sends an enqueue command containing the confirmed job (uppercase UUID
id, created in seconds since 2001, folder file URL, prompt, optional resumeID,
state "В очереди"). A job event confirms a durable write. A duplicate with
the same id and request returns the stored job. Conflicting delivery fails closed.

The worker offers only the FIFO head. Studio checks the approved folder and
privacy before sending permit with the matching id. Launch intent commits
before spawn. An init event binds the session. A successful result requires
a matching session, valid text, EOF and zero exit. A saved result is finalized
on restart even if its acknowledgement was lost. Uncertain runs never requeue.
Use resume for waiting rows after restart. Remove targets a queued id, cancel
targets a running id, pause prevents further offers and suspend also stops the
current child group. Losing stdin ends supervision and stops active execution.

The adapter uses the user's agy installation and account with a reduced
environment. The process runs as the same OS user. Use trusted workspaces only.
There is no network listener, automatic login service or independent scheduler.

## Synthetic checks

Run `cargo test --locked -p wimm-worker`. The process tests pass an explicit
temporary fixture via `--synthetic` (and `--hc` for Herdr). WIMM_TEST_MODE refuses an implicit CLI.
The repository root provides `scripts/test_wimm_worker.sh` for both suites.

## Execution contract v1

The same exclusive journal now stores remote attempts in execution_v1.
The execution command accepts a record and returns execution only after commit.
An update requires the next revision of the same request. Stale writes return
execution_error. Startup replays execution_history before ready. These rows
are never offered to agy or restarted by opening Studio. See
[the contract and Windows trial](../../../Services/WimmExecution/README.md).

## Herdr

`src/herdr.rs` is the whole Mac side of a remote attempt: it finds and runs
`hc` (`~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`; 90 s per call,
then the call is stopped), checks the machine name and the adapter folder,
and holds the delivery rules. Studio asks with one more pipe command and the
worker answers with the same call number, from a thread of its own, so the
local run is supervised meanwhile:

```json
{"op":"herdr","call":7,"ask":{"action":"status","machine":"sofia-01","folder":"C:\\Users\\u\\adapter","id":"<run id>"}}
{"event":"herdr","call":7,"ok":{"events":[]},"timing":{"ms":262,"steps":[{"step":"receipt","ms":261}]}}
{"event":"herdr","call":7,"error":{"kind":"pending","message":""},"timing":{"ms":350,"steps":[]}}
```

Every answer carries `timing`: the worker's time for the whole question and
for each `hc` call of it (`home`, `routes`, `receipt`, `ls`, `write`, `run`,
`read`), in milliseconds, never packet text. Studio writes it to its log.

| action | carries | `ok` |
| --- | --- | --- |
| `resolve` | | `folder`: the adapter folder made absolute on that machine |
| `routes` | | `routes` the host published |
| `deliver` | `request` | `started`: false when the attempt was started before |
| `status` | `id` | `events` of the receipt |

Error kinds: `pending` (no receipt yet), `lost` (the start ended without a
receipt; the message has the exit code and the last terminal lines),
`format` (the host answered outside the contract), `failed` (everything
else, with a message for the user).

`deliver` asks three things at once (they do not depend on each other): the
host's published routes, the attempt's receipt and its terminals labelled
`wimm.run=<id>`. Only with all three answers does it go on: a changed route
is refused, an attempt that already has a receipt or a terminal is not
started again. Then it writes `exchange/<id>.request.json`, and only then
starts `node cli.mjs start <id> --approval <SHA-256 of the bytes written>`
in a background terminal: three round trips to the host, not five. One start
runs at a time. No other command starts a
run, and nothing reads a terminal as a result: its last lines are quoted
only for a start that died without a receipt. Private mode is Studio's
check, made before a `deliver` is written into the pipe.

`--hc <path>` replaces the tool (tests: `tests/fake_hc.sh`, a script with
its state in files, no network). Under `WIMM_TEST_MODE` a worker without
`--hc` refuses every Herdr call. `hc` inherits the worker's environment,
which Studio limits to what `hc` needs.
