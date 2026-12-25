//! Applies the replies of `swift_reply.json` and the cases of `swift_apply.json` to invented workspaces and
//! compares the files with what Swift's `SecretaryPacket.apply` and `SecretaryBookkeeping.finish` left, recorded
//! before they were deleted. `apply_differences.json` holds what is written otherwise on purpose: why, and Rust's
//! value of each field that differs.
#![cfg(target_os = "macos")]
use chrono::{DateTime, FixedOffset};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use wimm_core::apply::{apply, Applied, Request};
use wimm_core::Store;

const NOW: &str = "2026-12-25T10:15:00Z";

#[test]
fn what_is_written_matches_swift() {
    let (recorded, replies) = (file("swift_apply.json"), file("swift_reply.json"));
    let expected = file("apply_differences.json");
    let mut expected: BTreeMap<&str, &Value> =
        expected.as_array().unwrap().iter().map(|row| (row["name"].as_str().unwrap(), &row["rust"])).collect();
    let own = recorded["cases"].as_array().unwrap();
    let applied: BTreeMap<&str, &Value> =
        recorded["replies"].as_array().unwrap().iter().map(|reply| (reply["name"].as_str().unwrap(), &reply["left"])).collect();
    let is_whole = |case: &&Value| case.get("reply").is_some() && case.get("completion").is_none() && case.get("status").is_none();
    let of_replies: Vec<(&Value, &Value)> = replies["cases"].as_array().unwrap().iter().filter(is_whole)
        .filter_map(|case| Some((case, *applied.get(case["name"].as_str().unwrap())?))).collect();
    assert!(own.len() > 190 && applied.len() > 550);
    assert_eq!(of_replies.len(), applied.len());

    // The disk is waited for most of the time.
    let mut all = side_by_side(own, |case| (&case["name"], of_case(&recorded, case)));
    all.extend(side_by_side(&of_replies, |(case, swift)| (&case["name"], of_reply(&replies, case, swift))));
    let mut differences = Vec::new();
    for (name, (ours, swift)) in all {
        let fields = swift.as_object().unwrap().keys().chain(ours.as_object().unwrap().keys());
        let differs = fields.filter(|key| ours.get(key.as_str()) != swift.get(key.as_str()));
        let found: Map<String, Value> = differs.map(|key| (key.clone(), ours.get(key).cloned().unwrap_or_default())).collect();
        if &json!(found) != expected.remove(name.as_str().unwrap()).unwrap_or(&json!({})) {
            differences.push(json!({"name":name, "rust":found}).to_string());
        }
    }
    assert!(differences.is_empty(), "{} differences\n{}", differences.len(), differences.join("\n"));
    assert!(expected.is_empty(), "no such case, or the same as in Swift: {:?}", expected.keys());
}

fn side_by_side<'a, T: Sync, R: Send>(items: &'a [T], made: impl Fn(&'a T) -> R + Sync) -> Vec<R> {
    std::thread::scope(|scope| {
        let parts: Vec<_> = items.chunks(items.len().div_ceil(4)).map(|part| scope.spawn(|| part.iter().map(&made).collect::<Vec<_>>())).collect();
        parts.into_iter().flat_map(|part| part.join().unwrap()).collect()
    })
}

/// What Rust and Swift left of a case of `swift_apply.json`.
fn of_case(recorded: &Value, case: &Value) -> (Value, Value) {
    let library = Library::of(recorded, case);
    let name = case["name"].as_str().unwrap();
    if let Some(path) = name.strip_prefix("changed after the check: ") {
        let text = fs::read_to_string(library.root.join(path)).unwrap() + " ";
        library.put(path, &text);
    }
    let answer = library.apply_case(recorded, case);
    let mut swift = case["left"].clone();
    for key in ["document", "queue", "change_log", "registry"] {
        if swift[key].is_number() {
            swift[key] = json!(text_of(recorded, &swift[key]));
        }
    }
    swift["registry"] = parsed(&swift["registry"]);
    (library.left(answer), swift)
}

/// The same for a reply of `swift_reply.json`, with digests in place of the files.
fn of_reply(replies: &Value, case: &Value, swift: &Value) -> (Value, Value) {
    let library = Library::new();
    for (path, text) in replies["workspaces"][case["workspace"].as_u64().unwrap() as usize].as_object().unwrap() {
        library.put(path, text_of(replies, text));
    }
    let mut packet = replies["packets"][case["packet"].as_u64().unwrap() as usize].clone();
    let given = |versions: Value, partial: bool| {
        let with_receipt = |version: &Value| {
            let mut receipt = version.clone();
            receipt.as_object_mut().unwrap().remove("id");
            receipt["noteID"] = json!("X");
            receipt["suppliedText"] = json!([]);
            if partial {
                receipt["partialView"] = json!({"totalBytes":9, "headBytes":1, "tailBytes":1});
            }
            (id(version), receipt)
        };
        versions.as_array().unwrap().iter().map(with_receipt).collect::<Vec<_>>()
    };
    let (sources, previews) = (given(packet["sources"].take(), false), given(packet["previews"].take(), true));
    packet["input"] = json!(text_of(replies, &packet["input"]));
    packet["new_sources"] = json!(packet["new_sources"].to_string());
    let answer = library.apply(packet, sources, previews, &case["reply"], case["lazy_check"] == true, &[]);
    let has_new_rows = answer.as_ref().is_ok_and(|applied| applied.written.iter().filter(|name| name.contains("registry")).count() > 1);
    let mut ours = library.left(answer);
    let mut swift = swift.clone();
    for (key, path) in FILES {
        ours[key] = fs::read(library.root.join(path)).map_or(Value::Null, |bytes| json!(digest(&bytes)));
    }
    // Swift set the rows of new sources without an indentation. Their contents are compared above.
    if has_new_rows {
        ours["registry"] = swift["registry"].clone();
    }
    let marks = ours["marks"].as_object().unwrap();
    ours["marks"] = marks.iter().map(|(file, mark)| (file.clone(), json!(format!("{} {}", mark["source"].as_str().unwrap(), mark["status"].as_str().unwrap())))).collect::<Map<_, _>>().into();
    for key in ["audit", "receipts", "result"] {
        ours.as_object_mut().unwrap().remove(key);
        swift.as_object_mut().unwrap().remove(key);
    }
    (ours, swift)
}

/// A case that changes every file, and one that leaves nothing to report.
const WHOLE: &str = "a new marker and a closing";
const CLEAN: &str = "nothing left to find";

fn library(name: &str) -> (Library, Value, Value) {
    let recorded = file("swift_apply.json");
    let case = recorded["cases"].as_array().unwrap().iter().find(|case| case["name"] == name).unwrap().clone();
    (Library::of(&recorded, &case), recorded, case)
}

fn lock_folder(path: &Path, is_locked: bool) {
    fs::set_permissions(path, fs::Permissions::from_mode(if is_locked { 0o555 } else { 0o755 })).unwrap();
}

#[test]
fn a_disk_that_refuses_the_first_write_leaves_the_library_as_it_was() {
    let (library, recorded, case) = library(WHOLE);
    let before = library.everything();
    let docs = library.root.join("docs");
    fs::create_dir(docs.join(".backups")).unwrap();
    lock_folder(&docs, true);
    let refused = library.apply_case(&recorded, &case).unwrap_err();
    lock_folder(&docs, false);
    assert!(refused.ends_with("Nothing applied."), "{refused}");
    assert_eq!(library.everything(), before);
}

#[test]
fn a_disk_that_refuses_a_later_write_is_told_with_what_was_written() {
    for (folder, written) in [("secretary", vec!["document"]), ("AgentState", vec!["document", "review queue", "change log", "registry's decisions"])] {
        let (library, recorded, case) = library(WHOLE);
        let before = library.everything();
        fs::create_dir(library.root.join("AgentState/SecretaryReads")).unwrap();
        lock_folder(&library.root.join(folder), true);
        let applied = library.apply_case(&recorded, &case);
        lock_folder(&library.root.join(folder), false);
        let applied = applied.unwrap();
        assert_eq!(applied.written, written, "{folder}");
        assert_eq!(applied.findings, [applied.stopped.unwrap()]);
        assert_eq!((applied.remaining, applied.boundary_after), (None, applied.boundary_before));
        let (book, after) = (json!(applied.bookkeeping), library.everything());
        assert_eq!((&book["stored"], &book["storedSources"]), (&json!(0), &json!([])));
        assert_eq!(book["registryUpdated"] == 0, folder == "secretary");
        assert_ne!(after["docs/me.md"], before["docs/me.md"]);
        assert_eq!(after.get("AgentState/marks.json"), before.get("AgentState/marks.json"));
        assert_eq!(after["docs/me.sources.json"] == before["docs/me.sources.json"], folder == "secretary");
        assert!(library.root.join(book["registryBackup"].as_str().unwrap()).exists());
        let copy = library.root.join(applied.backup.unwrap());
        assert_eq!(&fs::read(copy).unwrap(), &before["docs/me.md"]);
    }
}

/// The reply's own check refuses most of it earlier; a mark without a whole reading would lose the note.
#[test]
fn a_note_without_a_whole_reading_is_not_settled() {
    let (whole, recorded, case) = library(WHOLE);
    whole.apply_case(&recorded, &case).unwrap();
    let decided = json!(whole.read("secretary/runs/run/result.json")).as_str().map(|text| serde_json::from_str::<Value>(text).unwrap()).unwrap();
    let source = decided["source_decisions"][0]["source"].as_str().unwrap().to_string();
    let texts = |state: &str| json!([{"block":0, "label":"document", "state":state}]);
    let unknown = format!("{source}: no receipt of what the model was given.");
    let incomplete = "Packet has incomplete text coverage; nothing applied.".to_string();
    for (field, value, reason) in [
        ("suppliedText", texts("truncated"), &incomplete), ("suppliedText", texts("omitted"), &incomplete), ("suppliedText", Value::Null, &incomplete),
        ("partialView", json!({"totalBytes":9, "headBytes":1, "tailBytes":1}), &unknown), ("noteID", Value::Null, &unknown), ("", Value::Null, &unknown),
    ] {
        let library = Library::of(&recorded, &case);
        let before = library.everything();
        let mut sources = given(&case, "sources");
        // What the packet names stays; only the receipt is another one.
        let versions = sources.clone();
        if field.is_empty() {
            sources.retain(|(id, _)| *id != source);
        } else {
            sources.iter_mut().find(|(id, _)| *id == source).unwrap().1[field] = value;
        }
        let refused = library.apply_with(packet(&recorded, &case), versions, sources, given(&case, "previews"), &case["reply"], true, &[]).unwrap_err();
        assert_eq!((&refused, library.everything()), (reason, before), "{field}");
    }
}

#[test]
fn a_document_that_cannot_be_written_after_the_registry_is_not_listed_as_changed() {
    let recorded = file("swift_apply.json");
    let adds_a_linked_row = |case: &&Value| {
        let applied = Library::of(&recorded, case).apply_case(&recorded, case);
        applied.is_ok_and(|applied| applied.written.contains(&"registry") && json!(applied.bookkeeping)["referencesAdded"] != 0)
    };
    let case = recorded["cases"].as_array().unwrap().iter().find(adds_a_linked_row).unwrap();
    let library = Library::of(&recorded, case);
    let (link, folder) = (library.root.join("docs/me.md"), library.root.join("elsewhere"));
    fs::create_dir(&folder).unwrap();
    fs::rename(&link, folder.join("me.md")).unwrap();
    std::os::unix::fs::symlink(folder.join("me.md"), &link).unwrap();
    lock_folder(&folder, true);
    let applied = library.apply_case(&recorded, case);
    lock_folder(&folder, false);
    let applied = applied.unwrap();
    assert_eq!(applied.written, ["registry"]);
    let result: Value = serde_json::from_slice(&fs::read(library.root.join("secretary/runs/run/result.json")).unwrap()).unwrap();
    assert_eq!((&json!(applied.bookkeeping)["referencesAdded"], &result["changed_files"]), (&json!(0), &json!([])));
}

#[test]
fn without_the_lock_of_its_run_nothing_is_written() {
    let me = std::process::id();
    for holder in [json!({"pid":me, "run":"other"}), json!({"pid":me + 1, "run":"run"}), json!("?")] {
        let (library, recorded, case) = library(WHOLE);
        fs::write(library.root.join("secretary/runs/.lock"), holder.to_string()).unwrap();
        let before = library.everything();
        library.apply_case(&recorded, &case).unwrap_err();
        assert_eq!(library.everything(), before);
    }
}

#[test]
fn the_boundary_stops_at_the_oldest_note_that_waits_and_never_goes_back() {
    let day = |text: &str| DateTime::parse_from_rfc3339(text).unwrap();
    let (started, older, later) = (day("2026-12-20T12:00:00Z"), day("2026-12-10T08:00:00Z"), day("2026-12-24T00:00:00Z"));
    let boundary = |stored: Option<DateTime<FixedOffset>>, waits: bool, findings: &[&str]| {
        let (library, recorded, case) = library(CLEAN);
        assert_eq!(case["created"], started.timestamp_millis());
        if waits {
            let path = library.root.join("Recordings/waits.txt");
            fs::write(&path, "Новая заметка").unwrap();
            fs::File::options().write(true).open(path).unwrap().set_modified(older.into()).unwrap();
        }
        if let Some(stored) = stored {
            let path = library.root.join("AgentState/marks.json");
            let stored = stored.format("%Y-%m-%dT%H:%M:%SZ").to_string();
            let marks = json!({"schema":"AgentState@v1", "marks":{}, "pass":{"asOf":stored, "setAt":stored}});
            fs::write(path, marks.to_string()).unwrap();
        }
        let applied = library.apply(packet(&recorded, &case), given(&case, "sources"), given(&case, "previews"), &case["reply"], true, findings).unwrap();
        assert_eq!(applied.findings, findings);
        (applied.remaining, applied.boundary_after)
    };
    // Notes that no pass has seen, changed after this one began.
    let others = boundary(None, false, &[]).0.unwrap();
    let at = |date: DateTime<FixedOffset>| Some(date.timestamp_millis());
    assert_eq!(boundary(None, false, &[]), (Some(others), at(started)));
    assert_eq!(boundary(None, true, &[]), (Some(others + 1), at(older)));
    // No pass looks for a note older than what an earlier one has reached.
    assert_eq!(boundary(Some(started), true, &[]), (Some(others), at(started)));
    assert_eq!(boundary(Some(later), false, &[]), (Some(others), at(later)));
    assert_eq!(boundary(Some(older), false, &["README.md changed"]), (None, at(older)));
}

#[test]
fn a_linked_private_document_stays_one_and_each_pass_has_its_own_copy() {
    let (library, recorded, case) = library(WHOLE);
    let (link, real) = (library.root.join("docs/me.md"), library.root.join("docs/real.md"));
    let before = fs::read(&link).unwrap();
    fs::rename(&link, &real).unwrap();
    std::os::unix::fs::symlink("real.md", &link).unwrap();
    fs::set_permissions(&real, fs::Permissions::from_mode(0o600)).unwrap();
    let taken = library.root.join("docs/.backups/me.2026-12-25-101500-before-secretary.md");
    fs::create_dir(taken.parent().unwrap()).unwrap();
    fs::write(&taken, "earlier").unwrap();
    let applied = library.apply_case(&recorded, &case).unwrap();
    assert!(fs::symlink_metadata(&link).unwrap().is_symlink());
    assert_ne!(fs::read(&real).unwrap(), before);
    assert_eq!(fs::metadata(&real).unwrap().permissions().mode() & 0o777, 0o600);
    assert_eq!(applied.backup.as_deref(), Some("docs/.backups/me.2026-12-25-101500-before-secretary_2.md"));
    let copy = library.root.join(applied.backup.unwrap());
    assert_eq!(fs::metadata(&copy).unwrap().permissions().mode() & 0o777, 0o600);
    assert_eq!((fs::read(&taken).unwrap(), fs::read(copy).unwrap()), (b"earlier".to_vec(), before));
}

const FILES: [(&str, &str); 4] = [
    ("document", "docs/me.md"), ("registry", "docs/me.sources.json"), ("queue", "secretary/review_queue.md"), ("change_log", "secretary/change_log.md"),
];

struct Library {
    _dir: tempfile::TempDir,
    root: PathBuf,
}

impl Library {
    fn new() -> Library {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        for folder in ["docs", "Recordings", "Trash", "AgentState", "secretary/runs/run"] {
            fs::create_dir_all(root.join(folder)).unwrap();
        }
        fs::write(root.join("secretary/runs/.lock"), json!({"pid":std::process::id(), "run":"run"}).to_string()).unwrap();
        Library { _dir: dir, root }
    }

    fn of(recorded: &Value, case: &Value) -> Library {
        let library = Library::new();
        for (path, text) in case["files"].as_object().unwrap() {
            match text {
                Value::Null => fs::create_dir_all(library.root.join(path)).unwrap(),
                text => library.put(path, text_of(recorded, text)),
            }
        }
        library
    }

    fn apply_case(&self, recorded: &Value, case: &Value) -> Result<Applied, String> {
        self.apply(packet(recorded, case), given(case, "sources"), given(case, "previews"), &case["reply"], true, &[])
    }

    fn put(&self, path: &str, text: &str) {
        let path = self.root.join(path);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, text.replace("{root}", self.root.to_str().unwrap())).unwrap();
    }

    fn apply(
        &self, packet: Value, sources: Vec<(String, Value)>, previews: Vec<(String, Value)>, reply: &Value, lazy: bool, findings: &[&str],
    ) -> Result<Applied, String> {
        self.apply_with(packet, sources.clone(), sources, previews, reply, lazy, findings)
    }

    /// `receipts`: of the sources, which the packet names as `sources`.
    #[allow(clippy::too_many_arguments)]
    fn apply_with(
        &self, mut packet: Value, sources: Vec<(String, Value)>, receipts: Vec<(String, Value)>, previews: Vec<(String, Value)>, reply: &Value,
        lazy: bool, findings: &[&str],
    ) -> Result<Applied, String> {
        let version = |(id, receipt): &(String, Value)| {
            json!({"id":id, "file":receipt["file"], "sha256":receipt["sha256"], "text":receipt["text"], "analysis":receipt["analysis"]})
        };
        packet["sources"] = sources.iter().map(version).collect();
        packet["previews"] = previews.iter().map(version).collect();
        packet["document"] = json!(self.root.join("docs/me.md"));
        let receipts: Map<String, Value> = receipts.into_iter().chain(previews).collect();
        let asked = json!({
            "reply":{"packet":packet, "reply":reply, "completion":null, "status":null, "lazy_check":lazy},
            "run":"run", "receipts":receipts, "findings":findings, "comment":"test",
        });
        let asked: Request = serde_json::from_str(&asked.to_string().replace("{root}", self.root.to_str().unwrap())).unwrap();
        apply(&Store::at(&self.root), asked, now())
    }

    /// The files that a pass must not lose, by path.
    fn everything(&self) -> BTreeMap<String, Vec<u8>> {
        let names = ["docs/me.md", "docs/me.sources.json", "secretary/review_queue.md", "secretary/change_log.md", "AgentState/marks.json"];
        names.into_iter().filter_map(|name| Some((name.to_string(), fs::read(self.root.join(name)).ok()?))).collect()
    }

    fn read(&self, path: impl AsRef<Path>) -> Value {
        let text = fs::read_to_string(self.root.join(path));
        text.map_or(Value::Null, |text| json!(text.replace(self.root.to_str().unwrap(), "{root}")))
    }

    fn left(&self, answer: Result<Applied, String>) -> Value {
        let mut left: Map<String, Value> = FILES.iter().map(|(key, path)| (key.to_string(), self.read(path))).collect();
        left["registry"] = parsed(&left["registry"]);
        let mut marks = parsed(&self.read("AgentState/marks.json"));
        let mut marks = marks.get_mut("marks").and_then(Value::as_object_mut).map(std::mem::take).unwrap_or_default();
        for mark in marks.values_mut().filter(|mark| mark["markedAt"] == NOW) {
            mark["markedAt"] = json!("now");
        }
        left.insert("marks".into(), marks.into());
        let mut audit = parsed(&self.read("secretary/runs/run/registry-before-host.json"));
        if let Some(audit) = audit.as_object_mut() {
            for key in ["registry_sha256", "document_sha256", "document_bytes"] {
                audit.remove(key);
            }
            left.insert("audit".into(), json!(audit));
        }
        if let Value::String(log) = self.read("AgentState/SecretaryReads/run.jsonl") {
            left.insert("receipts".into(), log.lines().map(|line| parsed(&json!(line))).collect());
        }
        match answer {
            Ok(applied) => {
                assert_eq!(applied.stopped, None);
                let mut bookkeeping = json!(applied.bookkeeping);
                bookkeeping.as_object_mut().unwrap().remove("registryBackup");
                left.insert("bookkeeping".into(), bookkeeping);
                left.insert("result".into(), json!(applied.result));
            }
            Err(reason) => drop(left.insert("refused".into(), json!(reason))),
        }
        left.into()
    }
}

fn packet(recorded: &Value, case: &Value) -> Value {
    json!({
        "sha256":case["sha256"], "input":text_of(recorded, &case["input"]), "new_sources":case["new_sources"],
        "created":case["created"], "utc_offset":case["utc_offset"],
    })
}

fn given(case: &Value, key: &str) -> Vec<(String, Value)> {
    case[key].as_array().unwrap().iter().map(|given| (id(given), given["receipt"].clone())).collect()
}

fn now() -> DateTime<FixedOffset> {
    DateTime::parse_from_rfc3339(NOW).unwrap()
}

fn file(name: &str) -> Value {
    serde_json::from_slice(&fs::read(format!("{}/tests/{name}", env!("CARGO_MANIFEST_DIR"))).unwrap()).unwrap()
}

fn text_of<'a>(recorded: &'a Value, index: &Value) -> &'a str {
    recorded["texts"][index.as_u64().unwrap() as usize].as_str().unwrap()
}

/// A file that is no JSON is compared as text.
fn parsed(text: &Value) -> Value {
    text.as_str().and_then(|text| serde_json::from_str(text).ok()).unwrap_or(text.clone())
}

fn id(value: &Value) -> String {
    value["id"].as_str().unwrap().into()
}

fn digest(bytes: &[u8]) -> String {
    Sha256::digest(bytes).iter().map(|byte| format!("{byte:02x}")).collect()
}
