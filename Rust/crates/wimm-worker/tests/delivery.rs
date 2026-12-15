#![cfg(unix)]
use serde_json::{json, Value};
use std::{
    fs,
    io::{BufRead, BufReader, Write},
    os::unix::fs::PermissionsExt,
    process::{Command, Stdio},
    sync::mpsc,
    thread,
    time::Duration,
};

#[test]
fn repeated_delivery_launches_once() {
    let dir = std::env::temp_dir().join(format!("worker-redelivery-{}", std::process::id()));
    fs::create_dir(&dir).unwrap();
    let dir = dir.canonicalize().unwrap();
    let cli = dir.join("fixture");
    fs::write(&cli,r#"#!/bin/sh
set -eu
IFS= read -r line
echo launched >> count
echo '{"event":"init","conversation_id":"22222222-2222-2222-2222-222222222222"}'
echo '{"event":"result","result":{"conversation_id":"22222222-2222-2222-2222-222222222222","response":"ok","status":"SUCCESS"}}'
"#).unwrap();
    fs::set_permissions(&cli, fs::Permissions::from_mode(0o700)).unwrap();
    let id = "11111111-1111-1111-1111-111111111111";
    let enqueue = json!({"op":"enqueue","job":{"id":id,"created":42,"folder":url::Url::from_directory_path(&dir).unwrap().as_str(),"prompt":"fixture","state":"В очереди"}});
    let permit = json!({"op":"permit","id":id});
    for pass in 0..2 {
        let mut child = Command::new(env!("CARGO_BIN_EXE_wimm-worker"))
            .arg(dir.join("test.sqlite3"))
            .arg("--synthetic")
            .arg(&cli)
            .env("WIMM_TEST_MODE", "1")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let mut input = child.stdin.take().unwrap();
        let out = child.stdout.take().unwrap();
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            for line in BufReader::new(out).lines() {
                let value: Value = serde_json::from_str(&line.unwrap()).unwrap();
                if tx.send(value).is_err() {
                    break;
                }
            }
        });
        let event = || rx.recv_timeout(Duration::from_secs(5)).unwrap();
        if pass == 1 {
            let history = event();
            assert_eq!(history["event"], "history");
            assert_eq!(history["job"]["report"], "ok");
        }
        assert_eq!(event()["event"], "ready");
        writeln!(input, "{enqueue}").unwrap();
        if pass == 0 {
            assert_eq!(event()["event"], "job");
            assert_eq!(event()["event"], "offer");
            writeln!(input, "{permit}\n{permit}\n{enqueue}").unwrap();
            let mut answers = 0;
            loop {
                let e = event();
                if e["event"] == "job" && e["job"]["report"] == "ok" {
                    answers += 1;
                }
                if e["event"] == "idle" {
                    break;
                }
            }
            assert_eq!(answers, 1);
        } else {
            let e = event();
            assert_eq!(e["event"], "duplicate");
            assert_eq!(e["job"]["report"], "ok");
        }
        drop(input);
        assert!(child.wait().unwrap().success());
    }
    assert_eq!(fs::read_to_string(dir.join("count")).unwrap(), "launched\n");
    fs::remove_dir_all(dir).unwrap();
}
