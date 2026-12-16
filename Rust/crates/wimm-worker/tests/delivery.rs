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

/// Studio's `herdr` command end to end: the worker runs `hc` (here the fake
/// script, no network) and answers by call number.
#[test]
fn herdr_calls_go_through_hc() {
    let dir = std::env::temp_dir().join(format!("worker-herdr-{}", std::process::id()));
    fs::create_dir(&dir).unwrap();
    let dir = dir.canonicalize().unwrap();
    let hc = dir.join("hc");
    fs::copy(
        concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_hc.sh"),
        &hc,
    )
    .unwrap();
    fs::set_permissions(&hc, fs::Permissions::from_mode(0o700)).unwrap();
    let route = json!({"contractVersion":1,"executor":"fixture","host":"Box","environment":"demo",
        "contextSnapshot":"v1","capabilities":["readOnly","analysis"]});
    fs::write(dir.join("routes.json"), json!([route]).to_string()).unwrap();
    let id = "A1234567-0000-0000-0000-000000000001";
    let request = json!({"contractVersion":1,"runID":id,"matter":"D12","route":route,
        "prompt":"check","acceptance":"proof","context":"","requiredCapabilities":["analysis","readOnly"],
        "permissions":["read"],"restrictions":["noProjectWrites"]});
    let place = json!({"machine":"box","folder":"C:\\Users\\Test\\adapter"});
    let with = |action: &str, key: &str, value: Value| {
        let mut ask = place.clone();
        ask["action"] = json!(action);
        if !key.is_empty() {
            ask[key] = value;
        }
        ask
    };
    for real in [true, false] {
        let mut command = Command::new(env!("CARGO_BIN_EXE_wimm-worker"));
        command
            .arg(dir.join("test.sqlite3"))
            .arg("--synthetic")
            .arg(dir.join("no-agy"));
        if real {
            command.arg("--hc").arg(&hc);
        }
        let mut child = command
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
        let mut call = 0u64;
        let mut ask = |body: Value| -> Value {
            call += 1;
            writeln!(input, "{}", json!({"op":"herdr","call":call,"ask":body})).unwrap();
            loop {
                let event = rx.recv_timeout(Duration::from_secs(30)).unwrap();
                if event["event"] == "herdr" {
                    assert_eq!(event["call"], call);
                    return event;
                }
            }
        };
        if !real {
            let refused = ask(with("routes", "", Value::Null));
            assert_eq!(refused["error"]["kind"], "failed");
            assert_eq!(refused["error"]["message"], "Herdr недоступен в тестах.");
        } else {
            let resolved = ask(json!({"action":"resolve","machine":"box","folder":"adapter"}));
            assert_eq!(resolved["ok"]["folder"], "C:\\Users\\Test\\adapter");
            assert_eq!(ask(with("routes", "", Value::Null))["ok"]["routes"], json!([route]));
            let starts = || {
                let calls = fs::read_to_string(dir.join("calls")).unwrap();
                calls
                    .lines()
                    .filter(|line| line.starts_with("run "))
                    .map(String::from)
                    .collect::<Vec<String>>()
            };
            let started = ask(with("deliver", "request", request.clone()));
            assert_eq!(started["ok"], json!({"started": true}));
            // Every `hc` call of the start is timed: three checks, the packet, the run.
            let steps = started["timing"]["steps"].as_array().unwrap();
            assert_eq!(steps.len(), 5);
            assert!(steps.iter().all(|step| step["ms"].is_u64()));
            assert_eq!(steps[4]["step"], "run");
            assert!(started["timing"]["ms"].is_u64());
            let again = ask(with("deliver", "request", request.clone()));
            assert_eq!(again["ok"], json!({"started": false}));
            assert_eq!(starts().len(), 1);
            let packet = dir.join(format!("files/exchange/{id}.request.json"));
            let written: Value = serde_json::from_slice(&fs::read(&packet).unwrap()).unwrap();
            assert_eq!(written, request);
            let sum = Command::new("/usr/bin/shasum")
                .args(["-a", "256"])
                .arg(&packet)
                .output()
                .unwrap();
            let digest = String::from_utf8(sum.stdout).unwrap();
            let digest = digest.split_whitespace().next().unwrap();
            assert_eq!(digest.len(), 64);
            assert!(
                starts()[0].ends_with(&format!(
                    "--no-parent --label wimm.run={id} --label wimm.matter=D12 -- node cli.mjs start {id} --approval {digest} --exchange exchange"
                )),
                "{}",
                starts()[0]
            );
            assert_eq!(ask(with("status", "id", json!(id)))["error"]["kind"], "pending");
            fs::write(dir.join(format!("terminals/{id}")), "finished 1\n").unwrap();
            fs::write(dir.join("screen"), "Route is not published on this computer\n").unwrap();
            let lost = ask(with("status", "id", json!(id)));
            assert_eq!(lost["error"]["kind"], "lost");
            let why = lost["error"]["message"].as_str().unwrap();
            assert!(why.contains("код 1") && why.contains("not published"), "{why}");
            fs::create_dir(dir.join("events")).unwrap();
            let events = json!([{"runID":id,"sequence":1,"state":"В работе"}]);
            fs::write(dir.join(format!("events/{id}.json")), events.to_string()).unwrap();
            assert_eq!(ask(with("status", "id", json!(id)))["ok"]["events"], events);
            let last = ask(with("deliver", "request", request.clone()));
            assert_eq!(last["ok"], json!({"started": false}));
            assert_eq!(starts().len(), 1);
        }
        drop(ask);
        drop(input);
        assert!(child.wait().unwrap().success());
    }
    fs::remove_dir_all(dir).unwrap();
}
