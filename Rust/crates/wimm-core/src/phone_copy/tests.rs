//! A Mac and an iPhone with invented notes, and what goes between them.
use super::*;
use crate::conversation::{Attempt, Execution, Tone};
use crate::workspace_transfer::{export, install, offered as wanted, published};
use std::collections::BTreeMap;

const MODEL: &str = "claude-haiku-5-5";

struct Pair {
    dir: tempfile::TempDir,
    mac: Store,
    phone: Store,
    /// Seconds of the clock.
    time: std::cell::Cell<i64>,
}

/// Files one source under a heading of the document and settles the others.
struct Answering<'a> {
    source: &'a str,
    text: &'a str,
    asked: usize,
    /// What the attempt finds before it is answered.
    meanwhile: Box<dyn FnMut() + 'a>,
}

impl Asker for Answering<'_> {
    fn ask(&mut self, attempt: Attempt) -> Execution {
        self.asked += 1;
        (self.meanwhile)();
        let request = fs::read_to_string(attempt.folder.join("request.json")).unwrap();
        let prompt = serde_json::from_str::<Value>(&request).unwrap()["messages"][0]["content"].as_str().unwrap().to_string();
        let section = prompt.split("Раздел `").skip(1).find(|part| part.chars().take(200).collect::<String>().contains("Маяк")).unwrap();
        let section = section.split('`').next().unwrap();
        let others = ["S1", "S2", "S3"].into_iter().filter(|id| *id != self.source && prompt.contains(&format!("конец источника {id} ")));
        let others: Vec<Value> = others.map(|id| json!({"source":id, "reason":format!("повтор уже записанного про {id}")})).collect();
        let reply = json!({
            "summary":"маяк", "done_no_additions":others,
            "edits":[{"operation":"insert_under_heading", "section":section, "text":self.text, "sources":[self.source]}],
        });
        Execution { final_text: Some(reply.to_string()), cost_usd: Some(0.002), ..Execution::default() }
    }
    fn is_private(&self) -> bool {
        false
    }
    fn is_cancelled(&self) -> bool {
        false
    }
    fn tell(&mut self, _: Tone, _: String) {}
    fn began(&mut self, _: &str, _: &Path) {}
}

impl Pair {
    fn new() -> Pair {
        let dir = tempfile::tempdir().unwrap();
        let (mac, phone) = (Store::at(&dir.path().join("mac")), Store::at(&dir.path().join("phone")));
        let pair = Pair { dir, mac, phone, time: 0.into() };
        let sources: Vec<Value> = (0..2).map(|index| {
            pair.note(index, &format!("Заметка {index}: маяк пока только план."));
            json!({"source_id":format!("S{}", index + 1), "path":format!("../Recordings/n{index}.meta.json"), "note_file":format!("n{index}.txt"), "status":"pending", "reason":"unread"})
        }).collect();
        let registry = json!({"sources":sources, "source_count":2, "counts":{"pending":2}, "batches":[]}).to_string();
        for (name, text) in [
            ("docs/me.md", "# Документ\n\nСводка [S1].\n\n## Работа\n\n### Маяк\n\nСтарый факт [S1].\n\n[S1]: ../Recordings/n0.meta.json\n"),
            ("docs/me.sources.json", registry.as_str()), ("docs/me.people.json", "[]"),
            ("secretary/protocol/packet-edits.md", "Пиши только сказанное."), ("secretary/review_queue.md", "## Открытые вопросы\n\nНет.\n"),
            ("config/model_prices.json", r#"{"version":"test","models":{"claude-haiku-5-5":{"input":1,"output":5}}}"#),
            ("AgentState/marks.json", r#"{"schema":"AgentState@v1","marks":{},"pass":{"asOf":"2026-01-01T00:00:00Z","comment":"mac","setAt":"2026-01-01T00:00:00Z"}}"#),
        ] {
            put(&pair.mac.base_dir().join(name), text);
        }
        fs::create_dir_all(pair.mac.base_dir().join("secretary/runs")).unwrap();
        pair
    }

    /// iCloud gives both devices the note.
    fn note(&self, index: usize, text: &str) {
        for store in [&self.mac, &self.phone] {
            put(&store.recordings_dir().join(format!("n{index}.txt")), text);
            put(&store.recordings_dir().join(format!("n{index}.meta.json")), &json!({"recordingId":format!("n{index}")}).to_string());
        }
    }

    fn now(&self) -> DateTime<FixedOffset> {
        self.time.set(self.time.get() + 1);
        DateTime::from_timestamp(1_798_000_000 + self.time.get(), 0).unwrap().fixed_offset()
    }

    fn document(&self) -> PathBuf {
        self.mac.base_dir().join("docs/me.md")
    }

    fn text(&self) -> String {
        fs::read_to_string(self.document()).unwrap()
    }

    fn cloud(&self, name: &str) -> PathBuf {
        self.dir.path().join(name)
    }

    fn export(&self) -> Value {
        let asked = json!({"document":self.document(), "to":self.cloud("workspace")});
        export(&self.mac, &serde_json::from_value(asked).unwrap()).unwrap()
    }

    /// The Mac's archive goes up, and the phone looks at it.
    fn down(&self) -> Value {
        let made = self.export();
        if let Some(archive) = made.get("archive") {
            put(&self.cloud("workspace.json"), &archive.to_string());
            published(&self.mac, serde_json::from_value(json!({"sha256":archive["sha256"], "stamp":archive["stamp"]})).unwrap()).unwrap();
        }
        let archive = read(&self.cloud("workspace.json"));
        let asked = json!({"sha256":archive["sha256"], "version":archive["detail"]["version"]});
        let decision = offered(&self.phone, &serde_json::from_value(asked).unwrap()).unwrap()["decision"].take();
        if decision == "adopt" || decision == "conflict" {
            let asked = json!({"archive":self.cloud("workspace"), "sha256":archive["sha256"]});
            assert_eq!(adopt(&self.phone, &serde_json::from_value(asked).unwrap(), self.now()).unwrap()["decision"], decision);
        }
        decision
    }

    fn send(&self) -> Result<Value, String> {
        let made = result(&self.phone, &serde_json::from_value(json!({"to":self.cloud("result")})).unwrap())?;
        if let Some(archive) = made.get("archive") {
            put(&self.cloud("result.json"), &archive.to_string());
            sent(&self.phone, serde_json::from_value(json!({"sha256":archive["sha256"], "chain":archive["detail"]["chain"]})).unwrap()).unwrap();
        }
        Ok(made)
    }

    /// The Mac looks at the phone's result.
    fn up(&self) -> Result<Value, String> {
        let archive = read(&self.cloud("result.json"));
        let result = json!({"document":self.document(), "sha256":archive["sha256"], "detail":archive["detail"]});
        let answer = wanted(&self.mac, &serde_json::from_value(result.clone()).unwrap())?;
        if answer["wanted"] != true {
            return Ok(answer);
        }
        let asked = json!({"result":result, "archive":self.cloud("result")});
        install(&self.mac, &serde_json::from_value(asked).unwrap(), self.now(), "aaaa")
    }

    fn pass(&self, source: &str, text: &str, meanwhile: impl FnMut()) -> Result<Value, Refusal> {
        let model = json!({"executor":"claude-api", "program":null, "model":MODEL, "effort":null, "budget":1.0, "prices":null});
        let mut asker = Answering { source, text, asked: 0, meanwhile: Box::new(meanwhile) };
        pass(&self.phone, serde_json::from_value(json!({"source_kb":64, "model":model})).unwrap(), self.now(), "bbbb", &mut asker)
    }

    fn state(&self) -> Value {
        state(&self.phone)
    }

    fn copy(&self) -> Copy<'_> {
        Copy::of(&self.phone)
    }
}

fn put(path: &Path, text: &str) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, text).unwrap();
}

fn read(path: &Path) -> Value {
    serde_json::from_slice(&fs::read(path).unwrap()).unwrap()
}

fn marks_of(store: &Store) -> Value {
    read(&marks::directory(store).join("marks.json"))
}

/// Everything that a pass changes.
fn files(pair: &Pair) -> BTreeMap<&'static str, Vec<u8>> {
    let names = ["SecretaryWorkspace/docs/me.md", "SecretaryWorkspace/docs/me.sources.json", "SecretaryWorkspace/secretary/review_queue.md", "AgentState/marks.json"];
    names.into_iter().map(|name| (name, fs::read(pair.phone.base_dir().join(name)).unwrap_or_default())).collect()
}

#[test]
fn a_pass_on_the_phone_reaches_the_mac_and_comes_back() {
    let pair = Pair::new();
    assert_eq!(pair.state(), Value::Null);
    assert_eq!(pair.down(), "adopt");
    assert_eq!((pair.down(), pair.export()), (json!("current"), json!({"unchanged":true})));
    assert_eq!(marks_of(&pair.phone)["pass"]["comment"], "mac");
    assert_eq!(pair.send().unwrap(), json!({"nothing":true}));

    let answer = pair.pass("S2", "Маяк пока план [S2].", || {}).ok().unwrap();
    let report: Value = serde_json::from_str(answer["report"].as_str().unwrap()).unwrap();
    assert_eq!(report["validation"]["committed"], true, "{report}");
    assert_eq!(pair.state()["unsent_passes"], 1);
    assert!(texts(&pair.phone)["document"].as_str().unwrap().contains("Маяк пока план [S2]."));
    assert!(!pair.copy().before().exists());
    assert_eq!(pair.down(), "ahead");
    let made = pair.send().unwrap();
    assert_eq!((made["archive"]["detail"]["runs"].as_str().unwrap().len(), pair.send().unwrap()), (20, json!({"nothing":true})));
    let state = read(&pair.copy().root.join("state.json"));
    assert_eq!((&state["steps"][0]["costUSD"], &state["steps"][0]["used"], &state["steps"][0]["reviewed"]), (&json!(0.002), &json!(1), &json!(1)), "{state}");

    // A second one before the Mac wakes: both are installed together.
    pair.note(2, "Заметка 2: маяк покрасили.");
    pair.pass("S3", "Маяк покрасили [S3].", || {}).ok().unwrap();
    pair.send().unwrap();
    let before = pair.text();
    let installed = pair.up().unwrap();
    assert_eq!(installed["installed"]["runs"].as_array().unwrap().len(), 2, "{installed}");
    assert!(pair.text().contains("Маяк пока план [S2].") && pair.text().contains("Маяк покрасили [S3]."));
    let backup = installed["installed"]["backup"].as_str().unwrap();
    assert_eq!(fs::read_to_string(pair.mac.base_dir().join(backup)).unwrap(), before);
    let marks = marks_of(&pair.mac);
    assert_eq!((&marks["marks"]["n1.txt"]["status"], &marks["pass"]["comment"]), (&json!("applied"), &json!("mac")));
    assert_eq!(pair.up().unwrap(), json!({"known":true}));
    assert!(!pair.mac.base_dir().join("secretary/runs/.lock").exists());

    assert_eq!(pair.down(), "adopt");
    assert_eq!((&pair.state()["unsent_passes"], &pair.state()["dropped_passes"]), (&json!(0), &json!(0)));
    assert!(matches!(pair.pass("S1", "", || {}), Err(Refusal::Nothing)));
}

#[test]
fn a_mac_that_went_on_by_itself_keeps_its_text_and_the_phone_says_so() {
    let pair = Pair::new();
    pair.down();
    pair.pass("S2", "Маяк пока план [S2].", || {}).ok().unwrap();
    pair.send().unwrap();
    let made = fs::read(pair.copy().root.join("docs/me.md")).unwrap();
    let own = pair.text().replace("Старый", "Проверенный");
    fs::write(pair.document(), &own).unwrap();
    assert!(pair.up().unwrap()["rejected"].as_str().unwrap().contains("changed on this Mac"));
    assert_eq!((pair.text(), pair.up().unwrap()), (own, json!({"known":true})));
    assert_eq!(pair.down(), "conflict");
    assert_eq!((&pair.state()["unsent_passes"], &pair.state()["dropped_passes"]), (&json!(0), &json!(1)));
    let backups = fs::read_dir(pair.copy().root.join("docs/.backups")).unwrap();
    assert!(backups.flatten().any(|backup| fs::read(backup.path()).unwrap() == made));
    acknowledge(&pair.phone).unwrap();
    assert_eq!(pair.state()["dropped_passes"], 0);

    // One that the Mac installed before it went on was not lost.
    pair.pass("S2", "Маяк пока план [S2].", || {}).ok().unwrap();
    pair.send().unwrap();
    assert!(pair.up().unwrap()["installed"].is_object());
    fs::write(pair.document(), pair.text().replace("Проверенный", "Новый")).unwrap();
    assert_eq!((pair.down(), pair.state()["dropped_passes"].take()), (json!("conflict"), json!(0)));
}

/// iOS may end the app at any point of a pass. Then the copy is as before it, or the pass counts.
#[test]
fn a_pass_that_was_cut_off_is_finished_or_taken_back() {
    let pair = Pair::new();
    pair.down();
    pair.pass("S2", "Маяк пока план [S2].", || {}).ok().unwrap();
    pair.note(2, "Заметка 2: маяк покрасили.");
    let (before, copy) = (files(&pair), pair.copy());
    let state_file = copy.root.join("state.json");
    let earlier = fs::read(&state_file).unwrap();

    // While the model answers, another pass or a new copy has to wait.
    let (mut running, mut kept) = (Vec::new(), PathBuf::new());
    let aside = pair.dir.path().join("before");
    pair.pass("S3", "Маяк покрасили [S3].", || {
        running = fs::read(&state_file).unwrap();
        fs::create_dir_all(&aside).unwrap();
        for file in fs::read_dir(copy.before()).unwrap().flatten() {
            fs::copy(file.path(), aside.join(file.file_name())).unwrap();
        }
        kept = aside.clone();
        assert!(copy.turn().is_none());
        assert_eq!(pair.send().unwrap(), json!({"nothing":true}));
        assert_eq!(pair.down(), "current");
        assert!(matches!(pair.pass("S3", "", || {}), Err(Refusal::Because(reason)) if reason == BUSY));
    }).ok().unwrap();
    let after = files(&pair);
    let run = serde_json::from_slice::<Value>(&running).unwrap()["running"].as_str().unwrap().to_string();
    let record = copy.runs().join(&run).join("run.json");
    let cut_off = |changed: &[&'static str], has_record: bool| {
        for name in before.keys() {
            fs::write(pair.phone.base_dir().join(name), if changed.contains(name) { &after[name] } else { &before[name] }).unwrap();
        }
        fs::write(&state_file, &running).unwrap();
        fs::create_dir_all(copy.before()).unwrap();
        fs::read_dir(&kept).unwrap().flatten().for_each(|file| assert!(fs::copy(file.path(), copy.before().join(file.file_name())).is_ok()));
        let text = fs::read(&record).unwrap();
        if !has_record {
            fs::remove_file(&record).unwrap();
        }
        // The process that held it is gone.
        put(&copy.runs().join(".lock"), r#"{"pid":1,"run":"x"}"#);
        copy.turn().unwrap();
        copy.settled().unwrap();
        fs::write(&record, text).unwrap();
    };
    let names: Vec<&str> = before.keys().copied().collect();
    cut_off(&[], false);
    assert_eq!((files(&pair), pair.state()["unsent_passes"].take(), pair.state()["dropped_passes"].take()), (before.clone(), json!(1), json!(0)));
    for changed in [&names[1..2], &names[1..3], &names[..]] {
        cut_off(changed, false);
        assert_eq!((files(&pair), pair.state()["unsent_passes"].take(), pair.state()["dropped_passes"].take()), (before.clone(), json!(1), json!(1)), "{changed:?}");
        assert!(!copy.before().exists());
    }
    cut_off(&names, true);
    assert_eq!((files(&pair), pair.state()["unsent_passes"].take()), (after.clone(), json!(2)));
    pair.send().unwrap();
    assert_eq!(pair.up().unwrap()["installed"]["runs"].as_array().unwrap().len(), 2);

    // Files that no pass explains go back to the Mac's, and never stop everything.
    fs::write(&state_file, &earlier).unwrap();
    fs::remove_file(pair.phone.base_dir().join("SecretarySync/ledger.json")).unwrap();
    assert!(pair.send().unwrap_err().contains("does not match its last pass"));
    assert_eq!(pair.send().unwrap(), json!({"nothing":true}));
    assert_eq!(pair.down(), "conflict");
    assert_eq!((pair.down(), pair.state()["unsent_passes"].take()), (json!("current"), json!(0)));
}

#[test]
fn a_pass_that_could_not_be_sent_is_not_paid_for() {
    let pair = Pair::new();
    let refusal = |pair: &Pair| match pair.pass("S2", "", || panic!("nobody may be asked")) {
        Err(Refusal::Because(reason)) => reason,
        _ => panic!("a pass was made"),
    };
    assert_eq!(refusal(&pair), NO_WORKSPACE);
    put(&pair.mac.base_dir().join("secretary/threads.jsonl"), "{\"id\":\"c-1\",\"kind\":\"comment\",\"doc\":\"docs/me.md\",\"author\":\"owner\",\"at\":\"t\",\"text\":\"Почему так?\"}\n");
    pair.down();
    assert!(refusal(&pair).starts_with("1 open comment thread(s)"));
    fs::remove_file(pair.mac.base_dir().join("secretary/threads.jsonl")).unwrap();
    pair.down();
    let base = pair.copy().root.join("base-marks.json");
    fs::remove_file(&base).unwrap();
    assert!(refusal(&pair).contains("the marks it started from are unreadable"));
    // With no pass of its own the copy is taken again.
    assert_eq!((pair.down(), base.exists()), (json!("adopt"), true));
    fs::write(pair.copy().root.join("docs/me.md"), "# Чужое\n").unwrap();
    assert!(refusal(&pair).contains("does not match its last pass"));
    assert_eq!((pair.down(), pair.down()), (json!("conflict"), json!("current")));
}

#[test]
fn a_state_that_cannot_be_read_is_set_aside_and_told() {
    let pair = Pair::new();
    pair.down();
    fs::write(pair.copy().root.join("state.json"), "{\"documentName\":").unwrap();
    assert_eq!(pair.state(), Value::Null);
    assert_eq!(pair.down(), "conflict");
    assert_eq!(pair.state()["state_lost"], true);
    let names = fs::read_dir(&pair.copy().root).unwrap().flatten().map(|entry| entry.file_name().into_string().unwrap());
    assert_eq!(names.filter(|name| name.starts_with("state.json.unreadable-")).count(), 1);
    acknowledge(&pair.phone).unwrap();
    assert_eq!((pair.down(), pair.state()["state_lost"].take()), (json!("current"), json!(false)));
}

// MARK: - The Mac's side

#[test]
fn an_install_that_was_cut_off_is_taken_back_or_finished() {
    let pair = Pair::new();
    pair.down();
    pair.pass("S2", "Маяк пока план [S2].", || {}).ok().unwrap();
    pair.send().unwrap();
    let base = pair.mac.base_dir().to_path_buf();
    let names = ["docs/me.sources.json", "secretary/review_queue.md", "docs/me.md"];
    let all = || names.map(|name| fs::read(base.join(name)).unwrap());
    let (before, ledger, marks) = (all(), base.join("SecretarySync/ledger.json"), base.join("AgentState/marks.json"));
    let old = (fs::read(&ledger).unwrap(), fs::read(&marks).unwrap());
    pair.up().unwrap();
    let after = all();
    let installs = || {
        let mut found: Vec<PathBuf> = fs::read_dir(base.join("secretary/runs")).unwrap().flatten().map(|entry| entry.path()).filter(|path| path.to_string_lossy().contains("phone-install-")).collect();
        found.sort();
        found
    };
    let record = installs()[0].join("phone-install.json");
    assert!(!record.with_file_name("phone-result.wsa").exists());
    let mut started = read(&record);
    started["state"] = json!("started");
    let run = base.join("secretary/runs").join(started["runs"][0].as_str().unwrap());
    for written in 0..=3 {
        for folder in installs().iter().skip(1) {
            fs::remove_dir_all(folder).unwrap();
        }
        fs::write(&record, started.to_string()).unwrap();
        for (index, name) in names.iter().enumerate() {
            fs::write(base.join(name), if index < written { &after[index] } else { &before[index] }).unwrap();
        }
        fs::write(&ledger, &old.0).unwrap();
        fs::write(&marks, &old.1).unwrap();
        fs::remove_dir_all(&run).unwrap();
        fs::copy(pair.cloud("result"), record.with_file_name("phone-result.wsa")).unwrap();
        if written == 2 {
            // Nothing mixed goes to the phone, also when its result is not there any more.
            assert_eq!((pair.export().is_object(), all()), (true, before.clone()));
            assert_eq!(read(&record)["state"], "taken back");
        }
        let answer = pair.up().unwrap();
        assert_eq!(answer.get("already").is_some(), written == 3, "{written}: {answer}");
        assert_eq!((all(), run.join("run.json").exists()), (after.clone(), true), "{written}");
        assert_eq!(marks_of(&pair.mac)["marks"]["n1.txt"]["status"], "applied", "{written}");
    }

    // Somebody's own change since then is not touched.
    fs::write(&record, started.to_string()).unwrap();
    installs().iter().skip(1).for_each(|folder| fs::remove_dir_all(folder).unwrap());
    fs::write(&ledger, &old.0).unwrap();
    fs::write(base.join(names[2]), "# Своё\n").unwrap();
    assert!(pair.up().unwrap()["rejected"].is_string());
    assert_eq!((fs::read_to_string(base.join(names[2])).unwrap().as_str(), &read(&record)["state"]), ("# Своё\n", &json!("left as it was")));
}

#[test]
fn an_archive_waits_for_a_run_and_for_every_file() {
    let pair = Pair::new();
    let runs = pair.mac.base_dir().join("secretary/runs");
    let nothing = json!({"nothing":true});
    put(&runs.join(".lock"), &format!("{{\"pid\":{},\"run\":\"x\"}}", std::process::id()));
    assert_eq!(pair.export(), nothing);
    // One left by a killed run holds nothing.
    let mut gone = std::process::Command::new("true").spawn().unwrap();
    gone.wait().unwrap();
    put(&runs.join(".lock"), &format!("{{\"pid\":{},\"run\":\"x\"}}", gone.id()));
    assert!(pair.export()["archive"].is_object());

    let asked = || export(&pair.mac, &serde_json::from_value(json!({"document":pair.document(), "to":pair.cloud("x")})).unwrap());
    let queue = pair.mac.base_dir().join("secretary/review_queue.md");
    fs::remove_file(&queue).unwrap();
    fs::create_dir(&queue).unwrap();
    assert!(asked().unwrap_err().contains("queue.md could not be read"));
    fs::remove_dir(&queue).unwrap();
    assert!(asked().unwrap()["archive"].is_object());
    put(&pair.mac.base_dir().join("AgentState/marks.json"), "{\"marks\":");
    assert!(asked().unwrap_err().contains("cannot be read"));
}

#[test]
fn a_damaged_result_changes_nothing() {
    let pair = Pair::new();
    pair.down();
    pair.pass("S2", "Маяк пока план [S2].", || {}).ok().unwrap();
    pair.send().unwrap();
    let (archive, described) = (fs::read(pair.cloud("result")).unwrap(), read(&pair.cloud("result.json")));
    let whole = unpack(&archive).unwrap();
    let before = pair.text();
    let offer = |change: &dyn Fn(&mut Files)| {
        let mut files = whole.clone();
        change(&mut files);
        let bytes = pack(&files).unwrap();
        fs::write(pair.cloud("result"), &bytes).unwrap();
        let mut described = described.clone();
        described["sha256"] = json!(digest(&bytes));
        put(&pair.cloud("result.json"), &described.to_string());
        let answer = pair.up();
        assert_eq!(pair.text(), before);
        answer.unwrap_err()
    };
    assert!(offer(&|files| drop(files.remove(DELTA))).contains("incomplete"));
    assert!(offer(&|files| drop(files.insert(DOCUMENT.into(), b"# x\n".to_vec()))).contains("does not match its description"));
    assert!(offer(&|files| drop(files.insert(DELTA.into(), br#"{"a.txt":{"status":"new"}}"#.to_vec()))).contains("marks cannot be read"));
    // Only a run's own files are kept, and a name never leaves the folder of the runs.
    fs::write(pair.cloud("result"), &archive).unwrap();
    let mut files = whole.clone();
    files.insert("runs/phone/run.json".into(), b"{}".to_vec());
    files.insert("runs/20261225-101500-abcd/other.json".into(), b"{}".to_vec());
    let bytes = pack(&files).unwrap();
    fs::write(pair.cloud("result"), &bytes).unwrap();
    let mut described = described.clone();
    described["sha256"] = json!(digest(&bytes));
    put(&pair.cloud("result.json"), &described.to_string());
    assert!(pair.up().unwrap()["installed"].is_object());
    let runs = pair.mac.base_dir().join("secretary/runs");
    assert!(!runs.join("phone").exists() && !runs.join("20261225-101500-abcd").exists());
}

// MARK: - What Swift did

/// Recorded before this replaced it, in `tests/swift_workspace.json`. Phones and Macs of both kinds meet in iCloud, so
/// each side must take what the other's program made.
#[test]
fn archives_and_copies_are_swifts() {
    let recorded = fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/swift_workspace.json")).unwrap();
    let recorded: Value = serde_json::from_str(&recorded).unwrap();
    let data = |value: &Value| crate::session_store::from_base64(value.as_str().unwrap()).unwrap();
    let tree = |value: &Value| -> Files { value.as_object().unwrap().iter().map(|(name, bytes)| (name.clone(), data(bytes))).collect() };
    assert_eq!(recorded["packs"].as_array().unwrap().len(), 5);
    for row in recorded["packs"].as_array().unwrap() {
        let (files, packed) = (tree(&row["files"]), data(&row["packed"]));
        assert_eq!(unpack(&packed).unwrap(), files);
        assert!(pack(&files).unwrap() == packed, "{:?}", files.keys());
    }

    let dir = tempfile::tempdir().unwrap();
    let lay = |name: &str, files: Files| {
        let store = Store::at(&dir.path().join(name));
        for (path, bytes) in files {
            let path = store.base_dir().join(path);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, bytes).unwrap();
        }
        store
    };
    let laid = |store: &Store, name: &str| fs::read(store.base_dir().join(name)).unwrap_or_else(|error| panic!("{name}: {error}"));
    let is_same = |store: &Store, files: &Files, is_compared: &dyn Fn(&str) -> bool| {
        for (name, bytes) in files.iter().filter(|(name, _)| is_compared(name)) {
            let (ours, json) = (laid(store, name), |bytes: &[u8]| serde_json::from_slice::<Value>(bytes).ok());
            // The layout of JSON is each program's own.
            assert!(ours == *bytes || (json(&ours).is_some() && json(&ours) == json(bytes)), "{name}\n{}\n{}", String::from_utf8_lossy(&ours), String::from_utf8_lossy(bytes));
        }
    };

    let mac = lay("mac", tree(&recorded["mac"]));
    fs::create_dir_all(mac.base_dir().join("secretary/runs")).unwrap();
    let (document, archive) = (mac.base_dir().join("docs/me.md"), dir.path().join("archive"));
    let made = export(&mac, &serde_json::from_value(json!({"document":document, "to":archive})).unwrap()).unwrap();
    assert!(made["archive"].is_object(), "{made}");
    let swifts = data(&recorded["export"]["archive"]);
    assert_eq!((&made["archive"]["detail"], &made["archive"]["sha256"]), (&recorded["export"]["detail"], &json!(digest(&swifts))));

    let phone = lay("phone", tree(&recorded["adopted"]).into_iter().filter(|(name, _)| name.starts_with("Recordings/")).collect());
    let now = DateTime::from_timestamp(1_798_000_000, 0).unwrap().fixed_offset();
    let asked = json!({"archive":archive, "sha256":digest(&swifts)});
    assert_eq!(adopt(&phone, &serde_json::from_value(asked).unwrap(), now).unwrap()["decision"], "adopt");
    is_same(&phone, &tree(&recorded["adopted"]), &|name| !name.starts_with("AgentState/."));

    // The copy that Swift left after its pass, sent from here.
    let phone = lay("passed", tree(&recorded["passed"]));
    let made = result(&phone, &serde_json::from_value(json!({"to":archive})).unwrap()).unwrap();
    assert_eq!(made["archive"]["detail"], recorded["result"]["detail"]);
    let (ours, swifts) = (unpack(&fs::read(&archive).unwrap()).unwrap(), data(&recorded["result"]["archive"]));
    let theirs = unpack(&swifts).unwrap();
    assert_eq!(ours.keys().collect::<Vec<_>>(), theirs.keys().collect::<Vec<_>>());
    for (name, bytes) in &theirs {
        let json = |bytes: &[u8]| serde_json::from_slice::<Value>(bytes).ok();
        assert!(ours[name] == *bytes || json(&ours[name]) == json(bytes), "{name}");
    }

    // Swift's result, installed here.
    fs::write(&archive, &swifts).unwrap();
    let result = json!({"document":document, "sha256":digest(&swifts), "detail":recorded["result"]["detail"]});
    let answer = install(&mac, &serde_json::from_value(json!({"result":result, "archive":archive})).unwrap(), now, "aaaa").unwrap();
    assert_eq!(answer["installed"]["runs"], recorded["installed"]["runs"]);
    is_same(&mac, &tree(&recorded["installed"]["tree"]), &|name| !name.contains("phone-install-") && !name.contains(".backups/") && !name.starts_with("AgentState/."));
}
