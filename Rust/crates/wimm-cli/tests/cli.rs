//! End-to-end: the built `wimm` binary against a temporary library.

use std::io::Write;
use std::path::Path;
use std::process::{Command, Output, Stdio};

fn wimm(library: &Path) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_wimm"));
    command.arg("--library").arg(library).env("WIMM_PRIVATE_MODE", "0").env_remove("WIMM_MCP_TOOLS")
        // Never the installed one.
        .env("WIMM_SWIFT_CLI", "/no/such/wimm-cli");
    command
}

fn run_with_stdin(mut command: Command, input: &str) -> Output {
    let mut child = command.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();
    child.stdin.take().unwrap().write_all(input.as_bytes()).unwrap();
    child.wait_with_output().unwrap()
}

fn text(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

#[test]
fn create_search_get_and_recent() {
    let dir = tempfile::tempdir().unwrap();

    let mut create = wimm(dir.path());
    create.args(["notes", "create", "--title", "Поездка"]);
    let created = run_with_stdin(create, "Решили ехать в Гамбург на поезде.\n");
    assert!(created.status.success(), "{}", text(&created.stderr));
    let path = text(&created.stdout).trim().to_string();
    assert!(path.ends_with(".md") && Path::new(&path).exists(), "{path}");

    let found = wimm(dir.path()).args(["notes", "search", "гамбург", "поезд"]).output().unwrap();
    let found = text(&found.stdout);
    assert!(found.starts_with("1 note(s) match"), "{found}");
    assert!(found.contains("· text · Поездка") && found.contains("в Гамбург на поезде"), "{found}");

    let id = found.split(['[', ']']).nth(1).unwrap().to_string();
    let note = wimm(dir.path()).args(["notes", "get", &id[..6]]).output().unwrap();
    let note = text(&note.stdout);
    assert!(note.contains("--- primary document ---\n") && note.contains("Решили ехать в Гамбург на поезде."), "{note}");

    let recent = wimm(dir.path()).args(["notes", "recent", "--days", "1"]).output().unwrap();
    assert!(text(&recent.stdout).starts_with("1 note(s) in that window:"));

    let nothing = wimm(dir.path()).args(["notes", "search", "самолёт"]).output().unwrap();
    assert_eq!(text(&nothing.stdout).trim(), "No notes match \"самолёт\".");

    let past_the_end = wimm(dir.path()).args(["notes", "search", "гамбург", "--offset", "5"]).output().unwrap();
    assert_eq!(text(&past_the_end.stdout).trim(), "No more matches: 1 in all.");

    let missing = wimm(dir.path()).args(["notes", "get", "FFFFFFFF"]).output().unwrap();
    assert!(!missing.status.success());
    assert!(text(&missing.stderr).contains("No note matches"));
}

#[test]
fn mcp_speaks_json_rpc_on_stdio() {
    let dir = tempfile::tempdir().unwrap();
    let mut mcp = wimm(dir.path());
    mcp.arg("mcp");
    let requests = [
        r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{}}}"#,
        r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        r#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
        r#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"create_note","arguments":{"title":"Итог","markdown":"Купить билеты до пятницы"}}}"#,
        r#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"search_notes","arguments":{"query":"билет"}}}"#,
    ]
    .join("\n")
        + "\n";
    let output = run_with_stdin(mcp, &requests);
    assert!(output.status.success(), "{}", text(&output.stderr));
    let replies: Vec<serde_json::Value> =
        text(&output.stdout).lines().map(|line| serde_json::from_str(line).expect("stdout is only protocol")).collect();
    assert_eq!(replies.len(), 4, "the notification gets no reply");
    assert_eq!(replies[0]["result"]["serverInfo"]["name"], "wimm-rust");
    assert_eq!(replies[1]["result"]["tools"].as_array().unwrap().len(), 12, "seven note tools and five document tools");
    assert!(replies[2]["result"]["content"][0]["text"].as_str().unwrap().starts_with("Created Markdown note."));
    let found = replies[3]["result"]["content"][0]["text"].as_str().unwrap();
    assert!(found.contains("Купить билеты до пятницы"), "{found}");
}

#[test]
fn mcp_says_what_keeps_it_from_serving() {
    let dir = tempfile::tempdir().unwrap();
    let check = |tools: &str| wimm(dir.path()).args(["mcp", "--check"]).env("WIMM_MCP_TOOLS", tools).output().unwrap();
    let run = "search_notes,get_note,recent_notes,secretary_review_document,changed_notes,marked_notes";
    let new = check(run);
    assert!(!new.status.success() && text(&new.stderr).contains("no AgentState"), "{}", text(&new.stderr));
    std::fs::create_dir(dir.path().join("AgentState")).unwrap();
    let run = check(run);
    assert!(run.status.success() && run.stdout.is_empty(), "{}", text(&run.stderr));
    for (tools, reason) in [("get_note,b_tool,a_tool", "does not have a_tool, b_tool"), ("get_note_image", "needs the Swift wimm-cli")] {
        let more = check(tools);
        assert!(!more.status.success() && text(&more.stderr).contains(reason), "{}", text(&more.stderr));
    }
}

#[test]
fn mcp_refuses_in_private_mode() {
    let dir = tempfile::tempdir().unwrap();
    let mut mcp = wimm(dir.path());
    mcp.arg("mcp").env("WIMM_PRIVATE_MODE", "1");
    let output = run_with_stdin(
        mcp,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"recent_notes\",\"arguments\":{}}}\n",
    );
    let reply: serde_json::Value = serde_json::from_str(text(&output.stdout).trim()).unwrap();
    assert_eq!(reply["result"]["isError"], true);
    assert!(reply["result"]["content"][0]["text"].as_str().unwrap().contains("private mode"));
}

#[cfg(target_os = "macos")]
#[test]
fn private_mode_closes_a_running_session_at_once() {
    use std::io::{BufRead, BufReader, Write};
    let dir = tempfile::tempdir().unwrap();
    // `defaults` takes a path for a suite, so nothing stays in the user's settings.
    let suite = dir.path().join("switch");
    let switch = |on: &str| {
        let set = std::process::Command::new("/usr/bin/defaults").arg("write").arg(&suite).args(["privateMode", "-bool", on]).status();
        assert!(set.unwrap().success());
    };
    let mut mcp = wimm(dir.path());
    mcp.arg("mcp").env_remove("WIMM_PRIVATE_MODE").env("WIMM_DEFAULTS_SUITE", &suite);
    let mut server = mcp.stdin(std::process::Stdio::piped()).stdout(std::process::Stdio::piped()).spawn().unwrap();
    let mut requests = server.stdin.take().unwrap();
    let mut answers = BufReader::new(server.stdout.take().unwrap()).lines();
    for on in ["false", "true", "false"] {
        switch(on);
        writeln!(requests, "{}", r#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"recent_notes","arguments":{}}}"#).unwrap();
        let answer = answers.next().unwrap().unwrap();
        assert_eq!(answer.contains("private mode"), on == "true", "{on}: {answer}");
    }
    drop(requests);
    assert!(server.wait().unwrap().success());
}

#[test]
fn info_names_the_library() {
    let dir = tempfile::tempdir().unwrap();
    let output = wimm(dir.path()).arg("info").output().unwrap();
    let info = text(&output.stdout);
    assert!(info.contains("0 note(s)") && info.contains("private mode: off"), "{info}");
}

#[test]
fn sidecar_only_mirror_works_with_cli_and_mcp() {
    let full = tempfile::tempdir().unwrap();
    let full_rec = full.path().join("Recordings");
    std::fs::create_dir_all(&full_rec).unwrap();

    std::fs::write(full_rec.join("Wimm_2026-11-01_10-00-00_AAAAAAAA.m4a"), b"audio").unwrap();
    let audio_meta = r#"{"fileExtension":"m4a","title":"Поездка","transcription":{"transcript":"Решили ехать в Гамбург на поезде.","speechStatus":"speech"}}"#;
    std::fs::write(full_rec.join("Wimm_2026-11-01_10-00-00_AAAAAAAA.meta.json"), audio_meta).unwrap();

    let full_found = wimm(full.path()).args(["notes", "search", "гамбург"]).output().unwrap();
    assert!(full_found.status.success(), "{}", text(&full_found.stderr));
    let full_id = text(&full_found.stdout).split(['[', ']']).nth(1).unwrap().to_string();

    // Mirror keeps only sidecar (no .m4a).
    let mirror = tempfile::tempdir().unwrap();
    let mirror_rec = mirror.path().join("Recordings");
    std::fs::create_dir_all(&mirror_rec).unwrap();
    std::fs::write(mirror_rec.join("Wimm_2026-11-01_10-00-00_AAAAAAAA.meta.json"), audio_meta).unwrap();

    let info_out = wimm(mirror.path()).arg("info").output().unwrap();
    assert!(info_out.status.success(), "{}", text(&info_out.stderr));
    assert!(text(&info_out.stdout).contains("1 note(s)"), "{}", text(&info_out.stdout));

    let found = wimm(mirror.path()).args(["notes", "search", "гамбург"]).output().unwrap();
    assert!(found.status.success(), "{}", text(&found.stderr));
    let found_text = text(&found.stdout);
    assert!(found_text.starts_with("1 note(s) match"), "{found_text}");
    let mirror_id = found_text.split(['[', ']']).nth(1).unwrap().to_string();
    assert_eq!(mirror_id, full_id);

    let recent = wimm(mirror.path()).args(["notes", "recent"]).output().unwrap();
    assert!(recent.status.success(), "{}", text(&recent.stderr));
    assert!(text(&recent.stdout).starts_with("1 note(s) in that window:"));

    let note = wimm(mirror.path()).args(["notes", "get", &mirror_id[..8]]).output().unwrap();
    assert!(note.status.success(), "{}", text(&note.stderr));
    assert!(text(&note.stdout).contains("Решили ехать в Гамбург"), "{}", text(&note.stdout));
    let full_note = wimm(full.path()).args(["notes", "get", &mirror_id[..8]]).output().unwrap();
    assert_eq!(text(&note.stdout), text(&full_note.stdout), "a mirror reads the note as the Mac does");

    let mut mcp = wimm(mirror.path());
    mcp.arg("mcp").env("WIMM_MCP_TOOLS", "search_notes,recent_notes,get_note");
    let requests = [
        r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#,
        r#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search_notes","arguments":{"query":"гамбург"}}}"#,
        r#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"create_note","arguments":{"title":"t","markdown":"m"}}}"#,
    ]
    .join("\n")
        + "\n";
    let mcp_out = run_with_stdin(mcp, &requests);
    assert!(mcp_out.status.success(), "{}", text(&mcp_out.stderr));
    let replies: Vec<serde_json::Value> = text(&mcp_out.stdout)
        .lines()
        .map(|line| serde_json::from_str(line).expect("stdout is only protocol"))
        .collect();
    assert_eq!(replies.len(), 3);
    assert_eq!(replies[0]["result"]["tools"].as_array().unwrap().len(), 3);
    assert!(replies[1]["result"]["content"][0]["text"].as_str().unwrap().contains(&full_id));
    assert_eq!(replies[2]["result"]["isError"], true);
}

#[test]
fn trash_only_queues_a_request_and_can_cancel_it() {
    let dir = tempfile::tempdir().unwrap();
    let recordings = dir.path().join("Recordings");
    std::fs::create_dir_all(&recordings).unwrap();
    let name = "Wimm_2026-01-02_03-04-05_AAAA0001.md";
    std::fs::write(recordings.join(name), "Тестовая заметка").unwrap();
    std::fs::write(recordings.join("Wimm_2026-01-02_03-04-05_AAAA0001.meta.json"), "{}").unwrap();
    let queue = dir.path().join("Requests").join("trash");

    let dry = wimm(dir.path()).args(["notes", "trash", name]).output().unwrap();
    assert!(dry.status.success(), "{}", text(&dry.stderr));
    let dry = text(&dry.stdout);
    assert!(dry.starts_with("DRY RUN") && dry.contains(&format!("{name}  text  2026-01-02 03:04")), "{dry}");
    assert!(!queue.exists());

    let bad = wimm(dir.path()).args(["notes", "trash", "--apply", name, "missing.md"]).output().unwrap();
    assert!(!bad.status.success());
    assert!(text(&bad.stdout).contains("Rejected missing.md: not found in Recordings"));
    assert!(!queue.exists());

    let applied = wimm(dir.path()).args(["notes", "trash", "--apply", "--wait", "0", name]).output().unwrap();
    assert!(applied.status.success(), "{}", text(&applied.stderr));
    let applied = text(&applied.stdout);
    assert!(applied.contains("No receipt yet"), "{applied}");
    let id = applied.split("Request ").nth(1).unwrap().split(' ').next().unwrap().to_string();
    assert!(recordings.join(name).exists(), "the CLI never moves a note");
    assert!(queue.join(format!("{id}.request")).exists());

    let pending = text(&wimm(dir.path()).args(["notes", "trash", "--pending"]).output().unwrap().stdout);
    assert!(pending.contains("Waiting trash requests: 1") && pending.contains(name), "{pending}");

    let cancelled = wimm(dir.path()).args(["notes", "trash", "--cancel", &id]).output().unwrap();
    assert!(cancelled.status.success());
    assert!(text(&cancelled.stdout).contains("will not run"));
    assert!(queue.join(format!("{id}.cancelled")).exists() && !queue.join(format!("{id}.request")).exists());
    let pending = text(&wimm(dir.path()).args(["notes", "trash", "--pending"]).output().unwrap().stdout);
    assert!(pending.contains("No trash requests wait."), "{pending}");

    // A receipt as Studio writes it.
    let other = "6f1c3c1e-6a0e-4a8b-9a51-2f1f5a0b7c11";
    std::fs::write(
        queue.join(format!("{other}.receipt.json")),
        format!(
            r#"{{"version":1,"id":"{other}","finishedAt":"2026-01-02T03:05:00+01:00","status":"done",
               "notes":[{{"name":"{name}","result":"trashed","cloud":"queued"}}]}}"#
        ),
    )
    .unwrap();
    let pending = text(&wimm(dir.path()).args(["notes", "trash", "--pending"]).output().unwrap().stdout);
    assert!(pending.contains("deletion queued for iCloud"), "{pending}");
    let late = wimm(dir.path()).args(["notes", "trash", "--cancel", other]).output().unwrap();
    assert!(!late.status.success() && text(&late.stdout).starts_with("Too late"));
}
