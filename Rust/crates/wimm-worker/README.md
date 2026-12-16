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

Run `cargo test --locked -p wimm-worker`. The process test passes an explicit
temporary fixture via `--synthetic`. WIMM_TEST_MODE refuses an implicit CLI.
The repository root provides `scripts/test_wimm_worker.sh` for both suites.

## Execution contract v1

The same exclusive journal now stores remote attempts in execution_v1.
The execution command accepts a record and returns execution only after commit.
An update requires the next revision of the same request. Stale writes return
execution_error. Startup replays execution_history before ready. These rows
are never offered to agy or restarted by opening Studio. See
[the contract and Windows trial](../../../Services/WimmExecution/README.md).
