//! End-to-end: the built `wimm` binary against a temporary library.

use std::io::Write;
use std::path::Path;
use std::process::{Command, Output, Stdio};

fn wimm(library: &Path) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_wimm"));
    command.arg("--library").arg(library).env("WIMM_PRIVATE_MODE", "0").env_remove("WIMM_MCP_TOOLS");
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
    assert!(note.contains("title: Поездка") && note.contains("## text\nРешили ехать"), "{note}");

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
    assert_eq!(replies[1]["result"]["tools"].as_array().unwrap().len(), 4);
    assert!(replies[2]["result"]["content"][0]["text"].as_str().unwrap().starts_with("Created Markdown note."));
    let found = replies[3]["result"]["content"][0]["text"].as_str().unwrap();
    assert!(found.contains("Купить билеты до пятницы"), "{found}");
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

#[test]
fn info_names_the_library() {
    let dir = tempfile::tempdir().unwrap();
    let output = wimm(dir.path()).arg("info").output().unwrap();
    let info = text(&output.stdout);
    assert!(info.contains("0 note(s)") && info.contains("private mode: off"), "{info}");
}
