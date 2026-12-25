//! iCloud in memory, which refuses a save over a version that was not seen, as CloudKit does, and two devices that go
//! through the steps that Swift goes through. The clock is invented. Every edit is dated after the real time, which the
//! files that the engine writes have.
use std::cell::{Cell, RefCell};
use std::collections::BTreeMap;
use std::os::unix::fs::PermissionsExt;

use super::super::upload::{self, Step};
use super::super::{code, from_millis};
use super::*;
use crate::identity::iso8601;
use crate::store::sidecar_path;
use crate::{history, runs, sidecar, trash_files};

const AUDIO: &str = "Wimm_2026-11-11_10-00-00_AAAAAAAA.m4a";
const TYPED: &str = "Wimm_2026-11-11_10-00-01_BBBBBBBB.md";

type Hook = Box<dyn FnOnce(&World)>;

#[derive(Debug, Clone, Default)]
struct Record {
    texts: BTreeMap<String, String>,
    numbers: BTreeMap<String, i64>,
    times: BTreeMap<String, i64>,
    assets: BTreeMap<String, Vec<u8>>,
    tag: String,
}

impl Record {
    fn summary(&self, id: &str) -> Summary {
        Summary { id: id.into(), updated_at: self.times["updatedAt"], is_deleted: self.numbers["isDeleted"] != 0, tag: Some(self.tag.clone()) }
    }

    fn head(&self, id: &str) -> Head {
        let count = self.numbers.get("assetCount").copied().unwrap_or(0);
        let paths: Vec<_> = (0..count).map(|index| self.texts.get(&format!("asset{index}RelativePath"))).collect();
        let head = json!({"summary":self.summary(id), "manifest":self.texts.get("manifestJSON"), "assets":paths});
        serde_json::from_value(head).unwrap()
    }
}

#[derive(Default)]
struct Cloud {
    records: BTreeMap<String, Record>,
    tags: usize,
    /// Every request is answered with this.
    trouble: Option<CloudError>,
    /// The next save arrives, but its answer does not.
    loses_next_answer: bool,
    uploads: usize,
    deletions: usize,
    fetches: usize,
    requests: usize,
    /// The numbers that the last fetch asked for.
    asked: Vec<usize>,
}

#[derive(Debug)]
enum Refused {
    /// `serverRecordChanged`.
    Raced,
    Error(CloudError),
}

fn trouble(code: Option<i64>, retry_after: Option<f64>) -> CloudError {
    CloudError { code, retry_after, text: "invented".into() }
}

fn offline() -> CloudError {
    trouble(Some(code::NETWORK_UNAVAILABLE), None)
}

struct World {
    dir: tempfile::TempDir,
    cloud: RefCell<Cloud>,
    devices: [RefCell<Store>; 2],
    clock: Cell<Time>,
    start: Time,
    /// Run once: after the files were read, before they are handed over.
    during_fetch: RefCell<Option<Hook>>,
    /// Run once: between the look at the record and the save.
    during_save: RefCell<Option<Hook>>,
    log: RefCell<Vec<String>>,
    /// All that `rewrite` wrote.
    written: RefCell<Vec<String>>,
}

const A: usize = 0;
const B: usize = 1;

impl World {
    fn new() -> World {
        let dir = tempfile::tempdir().unwrap();
        let device = |name: &str| {
            let store = Store::at(dir.path().join(name));
            store.ensure_dirs().unwrap();
            RefCell::new(store)
        };
        let start = Utc::now();
        World {
            devices: [device("a"), device("b")],
            dir,
            cloud: RefCell::default(),
            clock: Cell::new(start),
            start,
            during_fetch: RefCell::default(),
            during_save: RefCell::default(),
            log: RefCell::default(),
            written: RefCell::default(),
        }
    }

    fn now(&self) -> Time {
        self.clock.get()
    }

    fn wait(&self, seconds: i64) {
        self.clock.set(self.now() + TimeDelta::seconds(seconds));
    }

    fn store(&self, device: usize) -> Store {
        self.devices[device].borrow().clone()
    }

    /// The program starts anew: nothing is left but what is on the disk.
    fn restart(&self, device: usize) {
        let old = self.store(device).base_dir().to_path_buf();
        let new = self.dir.path().join(Uuid::new_v4().to_string());
        fs::rename(old, &new).unwrap();
        // The ended process holds no lock.
        let _ = fs::remove_file(new.join("sync/state.lock"));
        *self.devices[device].borrow_mut() = Store::at(new);
    }

    fn set_trouble(&self, trouble: Option<CloudError>) {
        self.cloud.borrow_mut().trouble = trouble;
    }

    // MARK: - The calls to CloudKit

    fn asked<T>(&self, act: impl FnOnce(&mut Cloud) -> T) -> Result<T, CloudError> {
        let mut cloud = self.cloud.borrow_mut();
        cloud.requests += 1;
        match &cloud.trouble {
            Some(error) => Err(error.clone()),
            None => Ok(act(&mut cloud)),
        }
    }

    fn head(&self, id: &str) -> Result<Option<Head>, CloudError> {
        self.asked(|cloud| cloud.records.get(id).map(|record| record.head(id)))
    }

    fn fetch(&self, id: &str, numbers: &[usize]) -> Result<(Vec<Asset>, Option<String>), CloudError> {
        let folder = self.dir.path().join(Uuid::new_v4().to_string());
        fs::create_dir(&folder).unwrap();
        let answer = self.asked(|cloud| {
            cloud.fetches += 1;
            cloud.asked = numbers.to_vec();
            let record = &cloud.records[id];
            let assets = numbers.iter().filter_map(|number| {
                let key = format!("asset{number}");
                let path = folder.join(&key);
                fs::write(&path, record.assets.get(&key)?).unwrap();
                let field = |field: &str| record.texts.get(&format!("{key}{field}"));
                let asset = json!({
                    "index":number, "path":path, "role":field("Role"), "name":field("Name"), "relative":field("RelativePath"),
                });
                Some(serde_json::from_value(asset).unwrap())
            });
            (assets.collect(), Some(record.tag.clone()))
        });
        let hook = self.during_fetch.borrow_mut().take();
        hook.into_iter().for_each(|hook| hook(self));
        answer
    }

    /// `over` is the tag of the record that the fields were set on.
    fn save(&self, id: &str, plan: &Value, over: Option<&str>) -> Result<String, Refused> {
        // Read when the save begins.
        let assets = plan["assets"].as_array().unwrap().iter().map(|asset| {
            (asset["key"].as_str().unwrap().to_string(), fs::read(asset["path"].as_str().unwrap()).unwrap())
        });
        let assets: Vec<_> = assets.collect();
        let hook = self.during_save.borrow_mut().take();
        hook.into_iter().for_each(|hook| hook(self));
        self.asked(|cloud| {
            if cloud.records.get(id).map(|record| record.tag.as_str()) != over {
                return Err(Refused::Raced);
            }
            cloud.tags += 1;
            let tag = format!("t{}", cloud.tags);
            let record = cloud.records.entry(id.into()).or_default();
            let before = record.times.get("updatedAt").copied();
            record.texts.extend(serde_json::from_value::<BTreeMap<_, _>>(plan["fields"]["texts"].clone()).unwrap());
            record.numbers.extend(serde_json::from_value::<BTreeMap<_, _>>(plan["fields"]["numbers"].clone()).unwrap());
            record.times.extend(serde_json::from_value::<BTreeMap<_, _>>(plan["fields"]["times"].clone()).unwrap());
            record.assets.extend(assets);
            record.tag = tag.clone();
            assert!(before.is_none_or(|before| before / 1000 < record.times["updatedAt"] / 1000), "every version is later");
            assert_eq!(record.texts["syncId"], id);
            match record.numbers["isDeleted"] {
                0 => cloud.uploads += 1,
                _ => cloud.deletions += 1,
            }
            if std::mem::take(&mut cloud.loses_next_answer) {
                return Err(Refused::Error(offline()));
            }
            Ok(tag)
        })
        .unwrap_or_else(|error| Err(Refused::Error(error)))
    }

    // MARK: - What Swift does

    fn said(&self, answer: Result<Value, String>) -> Result<Value, CloudError> {
        let answer = answer.map_err(|text| CloudError { code: None, retry_after: None, text })?;
        self.log.borrow_mut().extend(answer["log"].as_array().into_iter().flatten().map(|line| line.as_str().unwrap().to_string()));
        Ok(answer)
    }

    fn receive(&self, device: usize, summary: &Summary) -> Result<bool, CloudError> {
        let store = &self.store(device);
        let answer = self.said(receive(store, summary, self.now()))?;
        if let Some(is_changed) = answer["done"]["changed"].as_bool() {
            return Ok(is_changed);
        }
        assert_eq!(answer, json!({"fetch_head":true}));
        let head = self.head(&summary.id)?.unwrap();
        let mut answer = self.said(files(store, summary, &head))?;
        if answer["deleted"] == true {
            return self.receive(device, &head.summary);
        }
        loop {
            if let Some(is_changed) = answer["done"]["changed"].as_bool() {
                return Ok(is_changed);
            }
            let numbers: Vec<usize> = serde_json::from_value(answer["fetch"].clone()).unwrap();
            let (assets, tag) = self.fetch(&summary.id, &numbers)?;
            answer = self.said(arrived(store, answer["receipt"].as_str().unwrap(), &assets, tag.as_deref(), self.now()))?;
        }
    }

    /// Returns whether every record was taken in.
    fn download(&self, device: usize, full: bool, recent: bool) -> bool {
        let store = &self.store(device);
        let window = window(store, full, recent, self.now()).unwrap();
        let since = window["since"].as_i64().unwrap_or(i64::MIN);
        let listed = self.asked(|cloud| {
            let summaries = cloud.records.iter().map(|(id, record)| record.summary(id));
            summaries.filter(|summary| summary.updated_at > since).collect::<Vec<_>>()
        });
        let listed = match listed {
            Ok(listed) => listed,
            Err(error) => {
                self.said(failed(store, None, &error, self.now())).unwrap();
                return false;
            }
        };
        let notes = self.said(unseen(store, listed, self.now())).unwrap()["notes"].clone();
        let mut is_whole = true;
        for summary in serde_json::from_value::<Vec<Summary>>(notes).unwrap() {
            if let Err(error) = self.receive(device, &summary) {
                is_whole = false;
                if self.said(failed(store, Some(&summary.id), &error, self.now())).unwrap()["stops"] == true {
                    break;
                }
            }
        }
        if is_whole {
            window_done(store, from_millis(window["started"].as_i64().unwrap())).unwrap();
        }
        is_whole
    }

    /// `false` when the pass stops here.
    fn send(&self, device: usize, id: &str, step: Step) -> bool {
        let store = &self.store(device);
        let sent = (|| {
            let mut merges = 0;
            loop {
                if step == Step::Note && self.said(upload::ready(store, id, &[]))?["is_ready"] != true {
                    return Ok(());
                }
                let head = self.head(id)?;
                let answer = self.said(match step {
                    Step::Note => upload::plan(store, id, head.as_ref(), self.now()),
                    Step::Delete => upload::delete_plan(store, id, head.as_ref(), self.now()),
                })?;
                if answer["nothing"] == true {
                    return Ok(());
                }
                let raced = || CloudError { code: None, retry_after: None, text: "changed in iCloud".into() };
                if answer["changed"].is_object() {
                    merges += 1;
                    if merges > 2 {
                        return Err(raced());
                    }
                    self.receive(device, &serde_json::from_value(answer["changed"].clone()).unwrap())?;
                    continue;
                }
                let plan = &answer["save"];
                let over = head.as_ref().and_then(|head| head.summary.tag.as_deref());
                let receipt = plan["receipt"].as_str().unwrap();
                match self.save(id, plan, over) {
                    Ok(tag) => {
                        self.said(match step {
                            Step::Note => upload::sent(store, receipt, Some(&tag), self.now()),
                            Step::Delete => upload::delete_sent(store, receipt),
                        })?;
                        return Ok(());
                    }
                    Err(Refused::Raced) if merges < 2 => merges += 1,
                    Err(Refused::Raced) => return Err(raced()),
                    Err(Refused::Error(error)) => return Err(error),
                }
            }
        })();
        let Err(error) = sent else { return true };
        self.said(upload::failed(store, id, step, &error, self.now())).unwrap()["stops"] != true
    }

    fn upload(&self, device: usize) {
        let outbox = self.said(upload::outbox(&self.store(device), self.now())).unwrap();
        for (list, step) in [("deletes", Step::Delete), ("notes", Step::Note)] {
            for id in outbox[list].as_array().unwrap() {
                if !self.send(device, id.as_str().unwrap(), step) {
                    return;
                }
            }
        }
    }

    fn pass(&self, device: usize, full: bool, recent: bool) {
        let asked = json!({"untracked":full, "edits":!recent || full, "capturing":[]});
        self.said(scan::queue(&self.store(device), &serde_json::from_value(asked).unwrap(), self.now())).unwrap();
        self.download(device, full, recent);
        self.upload(device);
        self.wait(1);
    }

    fn sync(&self, device: usize) {
        self.pass(device, false, false);
    }

    fn quick(&self, device: usize) {
        self.pass(device, false, true);
    }

    // MARK: - What the user does

    fn file(&self, device: usize, name: &str) -> PathBuf {
        self.store(device).recordings_dir().join(name)
    }

    fn exists(&self, device: usize, name: &str) -> bool {
        self.file(device, name).exists()
    }

    fn at(&self, seconds: i64) -> Time {
        self.start + TimeDelta::seconds(seconds)
    }

    /// What both editors write: the card, and a typed note's file.
    fn edit_at(&self, device: usize, name: &str, text: &str, date: Time) {
        let file = self.file(device, name);
        let meta = sidecar_path(&file);
        sidecar::mutate(&meta, |fields| {
            let mut card = fields.get("noteCard").and_then(Value::as_object).cloned().unwrap_or_default();
            card.insert("refined_text".into(), json!(text));
            card.insert("refined_edited_at".into(), json!((date.timestamp_millis() - 978_307_200_000) as f64 / 1000.0));
            fields.insert("noteCard".into(), card.into());
            true
        })
        .unwrap();
        touch(&meta, date);
        if name.ends_with(".md") {
            sidecar::write_atomically(&file, text.as_bytes(), None).unwrap();
            touch(&file, date);
        }
    }

    fn edit(&self, device: usize, name: &str, text: &str, seconds: i64) {
        self.edit_at(device, name, text, self.at(seconds));
    }

    /// An edit now, which leaves the text that it replaces in the history, as the editors do.
    fn rewrite(&self, device: usize, name: &str, text: &str) {
        if let Some(old) = self.refined(device, name).as_str() {
            history::keep(&self.store(device), name, old, local(self.now())).unwrap();
        }
        self.edit_at(device, name, text, self.now());
        self.written.borrow_mut().push(text.into());
    }

    /// A run on the file, which archives the one that it replaces.
    fn transcribe(&self, device: usize, name: &str, words: &str, date: Time) {
        let meta = sidecar_path(&self.file(device, name));
        sidecar::mutate(&meta, |fields| {
            let mut record = object(fields, "transcription").cloned().unwrap_or_default();
            runs::archive(&mut record, words, &iso8601(date)).ok().unwrap();
            record.extend([("transcript".into(), json!(words)), ("provider".into(), json!("p"))]);
            fields.insert("transcription".into(), record.into());
            true
        })
        .unwrap();
        touch(&meta, date);
    }

    fn add(&self, device: usize, name: &str) {
        self.said(scan::add(&self.store(device), &self.file(device, name), self.now())).unwrap();
    }

    fn edit_and_send(&self, device: usize, name: &str, text: &str, seconds: i64) {
        self.edit(device, name, text, seconds);
        self.add(device, name);
        self.upload(device);
        self.wait(1);
    }

    /// The files go first; the deletion is queued a moment later (`tell_trashed`).
    fn move_to_trash(&self, device: usize, name: &str) -> String {
        trash_files::to_trash(&self.store(device), name, local(self.now())).unwrap()
    }

    fn tell_trashed(&self, device: usize, trashed: &str, name: &str) -> bool {
        upload::trashed(&self.store(device), trashed, &format!("Recordings/{name}"), self.now()).unwrap()
    }

    fn trash(&self, device: usize, name: &str) -> String {
        let trashed = self.move_to_trash(device, name);
        assert!(self.tell_trashed(device, &trashed, name));
        trashed
    }

    fn restore(&self, device: usize, trashed: &str) -> String {
        let store = &self.store(device);
        let name = trash_files::restore(store, trashed).unwrap();
        assert!(upload::restored(store, &name, self.now()).unwrap());
        name
    }

    // MARK: - What is there

    fn meta(&self, device: usize, name: &str) -> Value {
        sidecar::read(&sidecar_path(&self.file(device, name))).map_or(Value::Null, Value::Object)
    }

    fn refined(&self, device: usize, name: &str) -> Value {
        self.meta(device, name)["noteCard"]["refined_text"].clone()
    }

    fn id(&self, name: &str) -> String {
        [A, B].into_iter().find_map(|device| meta::id_of(&self.file(device, name))).unwrap()
    }

    fn entry(&self, device: usize, id: &str) -> Entry {
        Ledger::with(&self.store(device), |ledger| Ok(ledger.entry(id).unwrap().clone())).unwrap()
    }

    fn kept(&self, device: usize, name: &str) -> Vec<String> {
        history::versions(&self.store(device), name).into_iter().map(|version| version.text).collect()
    }

    /// The note on both devices, with the text "base".
    fn seed(&self, name: &str) -> String {
        if !name.ends_with(".md") {
            fs::write(self.file(A, name), "audio").unwrap();
        }
        self.edit(A, name, "base", -100);
        self.add(A, name);
        self.sync(A);
        self.sync(B);
        assert_eq!(self.refined(B, name), "base");
        self.id(name)
    }

    fn counts(&self) -> (usize, usize, usize) {
        let cloud = self.cloud.borrow();
        (cloud.uploads, cloud.deletions, cloud.fetches)
    }

    #[track_caller]
    fn assert_quiet(&self) {
        let before = self.counts();
        for device in [A, B, A, B] {
            self.pass(device, true, false);
        }
        assert_eq!(self.counts(), before, "nothing is left to send or to fetch");
    }

    #[track_caller]
    fn assert_equal(&self, name: &str, story: &str) {
        let [a, b] = [A, B].map(|device| {
            let mut meta = self.meta(device, name);
            // When this device wrote the id: of no meaning to anybody else.
            meta.as_object_mut().unwrap().remove("syncUpdatedAt");
            (meta, fs::read(self.file(device, name)).unwrap())
        });
        assert_eq!(a, b, "{story}");
    }

    #[track_caller]
    fn assert_both(&self, name: &str, text: &str, lost: Option<&str>) {
        for device in [B, A, B] {
            self.sync(device);
        }
        for device in [A, B] {
            assert_eq!(self.refined(device, name), text);
            if name.ends_with(".md") {
                assert_eq!(fs::read_to_string(self.file(device, name)).unwrap(), text);
            }
        }
        self.assert_equal(name, "");
        let history = [self.kept(A, name), self.kept(B, name)].concat();
        if let Some(lost) = lost {
            assert!(history.iter().any(|kept| kept == lost), "{lost} is in no history: {history:?}");
        }
        self.assert_quiet();
    }

    /// An older build's save: whatever it holds, over whatever is there.
    fn rewrite_sidecar(&self, id: &str, change: impl FnOnce(&[u8]) -> Vec<u8>) {
        let mut cloud = self.cloud.borrow_mut();
        cloud.tags += 1;
        let tag = format!("t{}", cloud.tags);
        let record = cloud.records.get_mut(id).unwrap();
        let sidecar = record.assets.get_mut("asset1").unwrap();
        *sidecar = change(sidecar);
        record.tag = tag;
        let updated_at = record.times.get_mut("updatedAt").unwrap();
        *updated_at = (*updated_at + 1000).max(self.now().timestamp_millis());
    }

    /// Another device deleted the note at `time`.
    fn delete_elsewhere(&self, id: &str, time: Time) {
        let mut cloud = self.cloud.borrow_mut();
        cloud.tags += 1;
        let tag = format!("t{}", cloud.tags);
        let record = cloud.records.get_mut(id).unwrap();
        record.numbers.insert("isDeleted".into(), 1);
        record.times.insert("updatedAt".into(), time.timestamp() * 1000);
        record.tag = tag;
    }
}

fn touch(file: &Path, date: Time) {
    fs::File::open(file).unwrap().set_modified(date.into()).unwrap();
}

/// Which text is later, and which one is then shown and which one kept.
fn by_time(mine: i64, theirs: i64) -> (&'static str, Option<&'static str>) {
    if mine > theirs { ("from b", Some("from a")) } else { ("from a", Some("from b")) }
}

// MARK: - A record over an edit made here

/// "from a" and "from b" have the same size: size alone must not decide.
#[test]
fn a_push_never_drops_an_edit_that_was_not_queued() {
    for name in [AUDIO, TYPED] {
        for (mine, theirs) in [(120, 60), (60, 120)] {
            let world = World::new();
            world.seed(name);
            world.edit_and_send(A, name, "from a", theirs);
            world.edit(B, name, "from b", mine);
            world.quick(B);
            let (shown, lost) = by_time(mine, theirs);
            world.assert_both(name, shown, lost);
        }
    }
}

#[test]
fn an_edit_queued_offline_meets_a_remote_edit() {
    for (mine, theirs, name) in [(120, 60, AUDIO), (60, 120, TYPED)] {
        let world = World::new();
        let id = world.seed(name);
        world.set_trouble(Some(offline()));
        world.edit_and_send(B, name, "from b", mine);
        assert_eq!(world.entry(B, &id).status, Status::Failed);
        world.set_trouble(None);
        world.edit_and_send(A, name, "from a", theirs);
        world.quick(B);
        let (shown, lost) = by_time(mine, theirs);
        world.assert_both(name, shown, lost);
    }
}

#[test]
fn an_edit_while_the_files_come_down_survives() {
    for name in [AUDIO, TYPED] {
        let world = World::new();
        world.seed(name);
        world.edit_and_send(A, name, "from a", 60);
        *world.during_fetch.borrow_mut() = Some(Box::new(move |world| world.edit(B, name, "from b", 120)));
        world.quick(B);
        world.assert_both(name, "from b", Some("from a"));
    }
}

#[test]
fn a_clean_install_sends_nothing_and_keeps_the_tag() {
    let world = World::new();
    let id = world.seed(AUDIO);
    assert_eq!(world.counts(), (1, 0, 1));
    let entry = world.entry(B, &id);
    assert_eq!((entry.status, entry.cloud_change_tag.as_deref()), (Status::Downloaded, Some("t1")));
    assert_eq!(entry.local_relative_path, format!("Recordings/{AUDIO}"));
    world.assert_quiet();
    let log = world.log.borrow();
    let line = log.iter().find(|line| line.contains("downloaded")).unwrap();
    assert!(line.starts_with(&format!("[CloudSync] downloaded {id} sent=sidecar+original files=2 bytes=")), "{line}");
    assert!(line.contains(" skipped=0 seconds=") && line.contains(" lag=") && !line.contains("merged"), "{line}");
    assert!(log.iter().all(|line| line.starts_with("[CloudSync] ") && !line.contains("AAAAAAAA")), "{log:?}");
}

/// No place for the losing text: nothing is replaced, and the next pass tries again.
#[test]
fn a_failed_history_write_replaces_nothing() {
    let world = World::new();
    let id = world.seed(TYPED);
    world.edit_and_send(A, TYPED, "from a", 120);
    world.edit(B, TYPED, "from b", 60);
    let block = world.store(B).base_dir().join("NoteHistory");
    fs::write(&block, "x").unwrap();
    let before = world.entry(B, &id);
    assert!(!world.download(B, false, true));
    assert_eq!(fs::read_to_string(world.file(B, TYPED)).unwrap(), "from b");
    assert_eq!(world.refined(B, TYPED), "from b");
    assert_eq!(world.entry(B, &id), before);
    // An upload meets the same record, and does not go over it either.
    world.add(B, TYPED);
    world.upload(B);
    assert_eq!(world.counts().0, 2);
    assert_eq!(world.entry(B, &id).status, Status::Failed);

    fs::remove_file(block).unwrap();
    world.assert_both(TYPED, "from a", Some("from b"));
}

#[test]
fn a_damaged_remote_sidecar_changes_nothing_here() {
    let world = World::new();
    let id = world.seed(TYPED);
    world.edit_and_send(A, TYPED, "from a", 120);
    world.edit(B, TYPED, "from b", 60);
    world.rewrite_sidecar(&id, |_| b"not json".to_vec());
    world.quick(B);
    assert_eq!(fs::read_to_string(world.file(B, TYPED)).unwrap(), "from b");
    assert_eq!(world.refined(B, TYPED), "from b");
}

/// The app stopped after the install and before the ledger was written.
#[test]
fn a_restart_before_the_ledger_was_written_loses_nothing() {
    let world = World::new();
    world.seed(TYPED);
    world.edit_and_send(A, TYPED, "from a", 120);
    world.edit(B, TYPED, "from b", 60);
    let files = ["state.json", "state.json.journal.jsonl"];
    let folder = |world: &World| world.store(B).base_dir().join("sync");
    let saved = files.map(|name| fs::read(folder(&world).join(name)).ok());
    world.quick(B);
    world.restart(B);
    for (name, bytes) in files.iter().zip(saved) {
        let _ = fs::remove_file(folder(&world).join(name));
        bytes.into_iter().for_each(|bytes| fs::write(folder(&world).join(name), bytes).unwrap());
    }
    world.assert_both(TYPED, "from a", Some("from b"));
}

// MARK: - An upload over an edit that was not seen

#[test]
fn an_upload_merges_an_edit_it_has_not_seen() {
    for (mine, theirs, name) in [(120, 60, AUDIO), (60, 120, TYPED)] {
        let world = World::new();
        world.seed(name);
        world.edit_and_send(A, name, "from a", theirs);
        world.edit_and_send(B, name, "from b", mine);
        let (shown, lost) = by_time(mine, theirs);
        assert_eq!(world.kept(B, name), Vec::from_iter(lost));
        world.assert_both(name, shown, lost);
    }
}

/// The scan of the edits queues the one made here first; it must not hide the older one from elsewhere.
#[test]
fn a_full_pass_merges_an_older_remote_edit() {
    let world = World::new();
    world.seed(AUDIO);
    world.edit_and_send(A, AUDIO, "from a", 60);
    world.edit(B, AUDIO, "from b", 120);
    world.sync(B);
    assert_eq!(world.kept(B, AUDIO), ["from a"]);
    world.assert_both(AUDIO, "from b", Some("from a"));
}

#[test]
fn a_remote_save_during_the_upload_is_merged() {
    let world = World::new();
    world.seed(AUDIO);
    *world.during_save.borrow_mut() = Some(Box::new(|world| world.edit_and_send(A, AUDIO, "from a", 60)));
    world.edit_and_send(B, AUDIO, "from b", 120);
    assert_eq!(world.kept(B, AUDIO), ["from a"]);
    world.assert_both(AUDIO, "from b", Some("from a"));
}

#[test]
fn an_autosave_during_the_upload_goes_up_next() {
    let world = World::new();
    let id = world.seed(TYPED);
    *world.during_save.borrow_mut() = Some(Box::new(|world| world.edit(B, TYPED, "second", 120)));
    world.edit_and_send(B, TYPED, "first", 60);
    assert_eq!(world.entry(B, &id).status, Status::PendingUpload);
    world.assert_both(TYPED, "second", None);
}

#[test]
fn a_lost_upload_answer_converges() {
    let world = World::new();
    let id = world.seed(AUDIO);
    world.cloud.borrow_mut().loses_next_answer = true;
    world.edit_and_send(B, AUDIO, "from b", 60);
    assert_eq!(world.entry(B, &id).status, Status::Failed);
    world.assert_both(AUDIO, "from b", None);
}

/// A ledger of an older build: a download without a tag.
#[test]
fn an_entry_without_a_tag_is_judged_by_its_time() {
    let world = World::new();
    let id = world.seed(AUDIO);
    let old = world.entry(B, &id);
    let forget_tag = |world: &World| {
        let entry = Entry { cloud_change_tag: None, ..old.clone() };
        Ledger::with(&world.store(B), |ledger| ledger.downloaded(entry)).unwrap();
    };
    forget_tag(&world);
    let fetches = world.counts().2;
    world.edit_and_send(B, AUDIO, "from b", 60);
    assert_eq!(world.counts().2, fetches, "the first edit after the update costs no download");
    world.assert_both(AUDIO, "from b", None);

    world.edit_and_send(A, AUDIO, "from a", 120);
    forget_tag(&world);
    world.edit_and_send(B, AUDIO, "again b", 180);
    assert!(world.kept(B, AUDIO).contains(&"from a".into()));
    world.assert_both(AUDIO, "again b", Some("from a"));
}

/// The ledger is gone: the note on the disk is not fetched, but its first upload looks at the record before it goes over.
#[test]
fn a_note_adopted_from_the_disk_merges_before_its_first_upload() {
    let world = World::new();
    let id = world.seed(AUDIO);
    world.edit_and_send(A, AUDIO, "from a", 60);
    for name in ["state.json", "state.json.journal.jsonl"] {
        let _ = fs::remove_file(world.store(B).base_dir().join("sync").join(name));
    }
    world.restart(B);
    let fetches = world.counts().2;
    world.sync(B);
    assert_eq!(world.counts().2, fetches);
    assert_eq!(world.entry(B, &id).cloud_change_tag.as_deref(), Some(UNREAD));
    world.edit_and_send(B, AUDIO, "from b", 120);
    assert_eq!(world.kept(B, AUDIO), ["from a"]);
    world.assert_both(AUDIO, "from b", Some("from a"));
}

/// An older build saves over what it has not seen: the device with the later text puts it back, once.
#[test]
fn a_stale_overwrite_is_healed_with_one_upload() {
    let world = World::new();
    let id = world.seed(AUDIO);
    world.edit_and_send(A, AUDIO, "from a", 60);
    world.sync(B);
    let uploads = world.counts().0;
    let old = world.at(-100).timestamp() - 978_307_200;
    world.rewrite_sidecar(&id, |bytes| {
        let mut meta: Value = serde_json::from_slice(bytes).unwrap();
        meta["noteCard"] = json!({"refined_text":"base", "refined_edited_at":old});
        meta.to_string().into_bytes()
    });
    world.quick(A);
    assert_eq!(world.counts().0, uploads + 1);
    world.assert_both(AUDIO, "from a", Some("base"));
    assert_eq!(world.counts().0, uploads + 1);
}

#[test]
fn a_quiet_library_costs_no_requests_for_each_note() {
    let world = World::new();
    for index in 10..20 {
        let name = format!("Wimm_2026-11-13_10-00-{index}_DDDDDDDD.md");
        world.edit(A, &name, "note", -100);
        world.add(A, &name);
    }
    world.sync(A);
    world.sync(B);
    assert_eq!(world.counts(), (10, 0, 10));
    let requests = world.cloud.borrow().requests;
    world.assert_quiet();
    assert_eq!(world.cloud.borrow().requests, requests + 4);
}

/// An evening note has no card until somebody edits it.
#[test]
fn a_later_text_without_a_card_is_shown_on_both() {
    for is_met_by_card in [false, true] {
        let world = World::new();
        fs::write(world.file(A, TYPED), "base").unwrap();
        world.add(A, TYPED);
        world.sync(A);
        world.sync(B);
        let write = || {
            fs::write(world.file(A, TYPED), "from a").unwrap();
            touch(&world.file(A, TYPED), world.at(120));
        };
        if is_met_by_card {
            write();
            world.add(A, TYPED);
            world.upload(A);
            world.wait(1);
            world.edit(B, TYPED, "from b", 60);
            world.sync(B);
        } else {
            world.edit_and_send(B, TYPED, "from b", 60);
            write();
            world.quick(A);
        }
        world.assert_both(TYPED, "from a", Some("from b"));
    }
}

#[test]
fn transcripts_of_both_devices_stay() {
    let world = World::new();
    world.seed(AUDIO);
    world.transcribe(A, AUDIO, "words of a", world.at(60));
    world.sync(A);
    world.transcribe(B, AUDIO, "words of b", world.at(70));
    world.sync(B);
    for device in [A, B, A] {
        world.sync(device);
    }
    world.assert_equal(AUDIO, "");
    let record = world.meta(A, AUDIO)["transcription"].to_string();
    assert!(record.contains("words of a") && record.contains("words of b"), "{record}");
    world.assert_quiet();
}

// MARK: - Deletions

#[test]
fn a_deletion_goes_out_once_and_comes_in_once() {
    let world = World::new();
    let id = world.seed(AUDIO);
    let trashed = world.trash(A, AUDIO);
    world.sync(A);
    assert_eq!(world.counts(), (1, 1, 1));
    let entry = world.entry(A, &id);
    // Never the place in Trash.
    assert_eq!((entry.status, entry.local_relative_path), (Status::Uploaded, format!("Recordings/{AUDIO}")));
    assert!(world.store(A).trash_dir().join(trashed).exists());
    let summary = world.cloud.borrow().records[&id].summary(&id);
    assert!(world.receive(B, &summary).unwrap());
    assert!(!world.receive(B, &summary).unwrap(), "it is no news any more");
    assert!(!world.exists(B, AUDIO));
    let there = world.store(B).trash_dir().join(AUDIO);
    assert_eq!(sidecar::read(&sidecar_path(&there)).unwrap()["trashed"], true);
    let entry = world.entry(B, &id);
    assert_eq!((entry.status, entry.local_relative_path), (Status::Downloaded, format!("Recordings/{AUDIO}")));
    world.assert_quiet();
}

#[test]
fn a_deletion_of_a_note_that_was_never_here_changes_nothing() {
    let world = World::new();
    world.edit(A, TYPED, "base", -100);
    world.add(A, TYPED);
    world.sync(A);
    let id = world.id(TYPED);
    world.trash(A, TYPED);
    world.sync(A);
    let summary = world.cloud.borrow().records[&id].summary(&id);
    assert_eq!(unseen(&world.store(B), vec![summary.clone()], world.now()).unwrap(), json!({"notes":[]}));
    assert!(!world.receive(B, &summary).unwrap());
    assert_eq!(Ledger::with(&world.store(B), |ledger| Ok(ledger.entries().count())).unwrap(), 0);
}

/// The entry does not say "deleted" while the note is still there, and the window waits for it.
#[test]
fn a_note_that_cannot_be_moved_to_trash_is_not_marked() {
    let world = World::new();
    let id = world.seed(AUDIO);
    let before = world.entry(B, &id);
    let last = Ledger::with(&world.store(B), |ledger| Ok(ledger.last_sync_at())).unwrap();
    world.wait(600);
    world.trash(A, AUDIO);
    world.sync(A);
    let folder = world.store(B).trash_dir();
    fs::set_permissions(&folder, fs::Permissions::from_mode(0o500)).unwrap();
    world.sync(B);
    assert!(world.exists(B, AUDIO));
    assert_eq!(world.entry(B, &id), before);
    assert_eq!(Ledger::with(&world.store(B), |ledger| Ok(ledger.last_sync_at())).unwrap(), last);
    fs::set_permissions(&folder, fs::Permissions::from_mode(0o700)).unwrap();
    world.sync(B);
    assert!(!world.exists(B, AUDIO));
    world.assert_quiet();
}

#[test]
fn a_note_trashed_while_its_files_come_down_stays_trashed() {
    let world = World::new();
    world.seed(AUDIO);
    world.edit_and_send(A, AUDIO, "from a", 60);
    *world.during_fetch.borrow_mut() = Some(Box::new(|world| drop(world.move_to_trash(B, AUDIO))));
    world.quick(B);
    assert!(!world.exists(B, AUDIO));
    world.wait(100);
    world.tell_trashed(B, AUDIO, AUDIO);
    world.sync(B);
    world.sync(A);
    assert!(!world.exists(A, AUDIO) && !world.exists(B, AUDIO));
    world.assert_quiet();
}

#[test]
fn a_delete_during_the_upload_stays_queued() {
    let world = World::new();
    let id = world.seed(AUDIO);
    *world.during_save.borrow_mut() = Some(Box::new(|world| drop(world.trash(B, AUDIO))));
    world.edit_and_send(B, AUDIO, "from b", 60);
    assert_eq!(world.entry(B, &id).status, Status::PendingDelete);
    world.sync(B);
    world.sync(A);
    assert!(!world.exists(A, AUDIO) && !world.exists(B, AUDIO));
    world.assert_quiet();
}

#[test]
fn an_edit_later_than_the_deletion_keeps_the_note() {
    let world = World::new();
    let id = world.seed(AUDIO);
    world.edit(B, AUDIO, "from b", 120);
    world.delete_elsewhere(&id, world.at(60));
    world.quick(B);
    assert!(world.exists(B, AUDIO));
    world.assert_both(AUDIO, "from b", None);
}

/// The Mac transcribes a note that the phone has just deleted.
#[test]
fn a_transcript_later_than_the_deletion_does_not_bring_the_note_back() {
    for is_quick in [false, true] {
        let world = World::new();
        let id = world.seed(AUDIO);
        world.transcribe(B, AUDIO, "late", world.at(120));
        world.delete_elsewhere(&id, world.at(60));
        world.pass(B, false, is_quick);
        world.sync(A);
        assert!(!world.exists(A, AUDIO) && !world.exists(B, AUDIO));
        world.assert_quiet();
    }
}

#[test]
fn an_edit_earlier_than_the_deletion_goes_to_trash_with_the_note() {
    let world = World::new();
    let id = world.seed(TYPED);
    world.edit(B, TYPED, "from b", 60);
    world.delete_elsewhere(&id, world.at(120));
    world.sync(B);
    world.sync(A);
    assert!(!world.exists(A, TYPED) && !world.exists(B, TYPED));
    assert_eq!(fs::read_to_string(world.store(B).trash_dir().join(TYPED)).unwrap(), "from b");
    world.assert_quiet();
}

#[test]
fn a_restored_note_goes_over_its_own_deletion() {
    let world = World::new();
    let id = world.seed(AUDIO);
    let trashed = world.trash(B, AUDIO);
    world.sync(B);
    world.sync(A);
    assert!(!world.exists(A, AUDIO));
    let fetches = world.counts().2;
    assert_eq!(world.restore(B, &trashed), AUDIO);
    world.upload(B);
    assert_eq!(world.counts().2, fetches, "its own deletion is no news");
    assert_eq!(world.cloud.borrow().records[&id].numbers["isDeleted"], 0);
    world.wait(1);
    world.assert_both(AUDIO, "base", None);
}

#[test]
fn a_restore_before_the_deletion_was_sent_cancels_it() {
    let world = World::new();
    world.seed(AUDIO);
    world.set_trouble(Some(offline()));
    let trashed = world.trash(B, AUDIO);
    world.upload(B);
    world.restart(B);
    world.restore(B, &trashed);
    world.set_trouble(None);
    world.sync(B);
    assert_eq!(world.counts().1, 0);
    world.assert_both(AUDIO, "base", None);
}

#[test]
fn a_restore_after_a_lost_answer_to_the_deletion_stays() {
    let world = World::new();
    world.seed(AUDIO);
    world.cloud.borrow_mut().loses_next_answer = true;
    let trashed = world.trash(B, AUDIO);
    world.upload(B);
    assert_eq!(world.counts().1, 1);
    world.restore(B, &trashed);
    world.sync(B);
    assert!(world.exists(B, AUDIO));
    world.assert_both(AUDIO, "base", None);
}

/// The deletion arrived but its answer did not, so it is still queued when the other device restores the note.
#[test]
fn a_restore_elsewhere_overrules_an_old_queued_delete() {
    let world = World::new();
    world.seed(AUDIO);
    world.cloud.borrow_mut().loses_next_answer = true;
    let trashed = world.trash(B, AUDIO);
    world.upload(B);
    world.wait(1);
    world.sync(A);
    assert!(!world.exists(A, AUDIO));
    world.wait(2);
    world.restore(A, &trashed);
    world.upload(A);
    world.wait(1);
    // First through the upload alone, which must look before it deletes.
    world.upload(B);
    assert!(world.exists(B, AUDIO));
    world.assert_both(AUDIO, "base", None);
}

/// Deleted offline; meanwhile the other device sends a transcript, or an edit by hand.
#[test]
fn a_queued_delete_yields_only_to_a_later_edit_by_hand() {
    for name in [AUDIO, TYPED] {
        for (is_by_hand, has_pass) in [(false, true), (true, true), (false, false), (true, false)] {
            let world = World::new();
            world.seed(name);
            world.set_trouble(Some(offline()));
            world.trash(B, name);
            world.upload(B);
            world.set_trouble(None);
            world.wait(10);
            if is_by_hand {
                world.edit(A, name, "from a", 600);
            } else {
                world.transcribe(A, name, "late", world.at(600));
            }
            world.add(A, name);
            world.upload(A);
            world.wait(10);
            // Without a pass the deletion goes out before anything was listed.
            if has_pass { world.sync(B) } else { world.upload(B) }
            world.sync(A);
            world.sync(B);
            assert_eq!((world.exists(A, name), world.exists(B, name)), (is_by_hand, is_by_hand), "{name} {is_by_hand} {has_pass}");
            if is_by_hand {
                world.assert_both(name, "from a", None);
            }
            world.assert_quiet();
        }
    }
}

#[test]
fn a_deletion_leaves_another_records_file() {
    let world = World::new();
    let id = world.seed(AUDIO);
    // An old ledger: two records with one file.
    let old = Entry::new("OLD", &format!("Recordings/{AUDIO}"), Status::Downloaded, world.at(-500));
    Ledger::with(&world.store(B), |ledger| ledger.downloaded(old)).unwrap();
    let record = world.cloud.borrow().records[&id].clone();
    world.cloud.borrow_mut().records.insert("OLD".into(), record);
    world.delete_elsewhere("OLD", world.now());
    world.sync(B);
    assert!(world.exists(B, AUDIO));
    assert_eq!(world.entry(B, "OLD").cloud_change_tag.as_deref(), Some("t2"));
}

// MARK: - Trouble with iCloud

/// Deletions wait too, and nothing more is asked after the first refusal.
#[test]
fn a_throttle_holds_everything_back_until_it_is_over() {
    let world = World::new();
    world.seed(AUDIO);
    world.edit(B, TYPED, "typed", 60);
    world.add(B, TYPED);
    world.trash(B, AUDIO);
    world.set_trouble(Some(trouble(Some(code::REQUEST_RATE_LIMITED), Some(29.5))));
    let requests = world.cloud.borrow().requests;
    world.upload(B);
    world.upload(B);
    assert_eq!(world.cloud.borrow().requests, requests + 1);
    world.set_trouble(None);
    let store = world.store(B);
    let outbox = upload::outbox(&store, world.now()).unwrap();
    // The file has whole seconds, rounded up.
    assert!((30..=31).contains(&outbox["wait"].as_i64().unwrap()));
    assert_eq!((&outbox["deletes"], &outbox["notes"]), (&json!([]), &json!([])));
    world.wait(31);
    world.upload(B);
    assert_eq!((world.counts().0, world.counts().1), (2, 1));
}

#[test]
fn a_download_that_is_told_to_wait_says_so_to_the_uploads() {
    let world = World::new();
    world.seed(AUDIO);
    for id in [None, Some("X")] {
        let error = trouble(Some(code::ZONE_BUSY), Some(7200.0));
        let answer = failed(&world.store(B), id, &error, world.now()).unwrap();
        assert_eq!((&answer["stops"], &answer["awaits_network"]), (&json!(true), &json!(false)));
        assert_eq!(answer["log"].as_array().unwrap().len(), id.map_or(0, |_| 2));
    }
    let wait = upload::outbox(&world.store(B), world.now()).unwrap()["wait"].as_i64().unwrap();
    assert!((3600..=3601).contains(&wait), "{wait}");
    let other = failed(&world.store(B), Some("X"), &trouble(None, None), world.now()).unwrap();
    assert_eq!((&other["stops"], other["log"].as_array().unwrap().len()), (&json!(false), 1));
    assert_eq!(failed(&world.store(B), None, &offline(), world.now()).unwrap(), json!({"stops":true, "awaits_network":true, "log":[]}));
}

// MARK: - Which records

/// A long time without a network: the window reaches back from the last good pass, not from now.
#[test]
fn the_window_reaches_back_from_the_last_good_pass() {
    let world = World::new();
    let store = world.store(B);
    assert_eq!(window(&store, false, true, world.now()).unwrap()["since"], Value::Null);
    let last = world.at(-7200);
    window_done(&store, last).unwrap();
    world.set_trouble(Some(offline()));
    for _ in 0..3 {
        assert!(!world.download(B, false, true));
    }
    let since = |full, recent| window(&store, full, recent, world.now()).unwrap()["since"].clone();
    assert_eq!(since(false, true), (last - TimeDelta::minutes(10)).timestamp_millis());
    assert_eq!(since(false, false), (last - TimeDelta::days(14)).timestamp_millis());
    assert_eq!(since(true, true), Value::Null);
    world.set_trouble(None);
    assert!(world.download(B, false, true));
    assert_eq!(since(false, true), (world.now() - TimeDelta::minutes(10)).timestamp_millis());
}

#[test]
fn only_newer_records_are_news_and_the_newest_comes_first() {
    let world = World::new();
    let store = world.store(B);
    let summary = |id: &str, millis: i64| Summary { id: id.into(), updated_at: millis, is_deleted: false, tag: Some("t".into()) };
    let known = Entry::new("KNOWN", "Recordings/k.m4a", Status::Downloaded, from_millis(1_800_000_000_000));
    Ledger::with(&store, |ledger| ledger.downloaded(known)).unwrap();
    let listed = vec![summary("OLD", 1_700_000_000_000), summary("KNOWN", 1_800_000_000_400), summary("NEW", 1_800_000_000_000)];
    let notes = unseen(&store, listed, world.now()).unwrap()["notes"].clone();
    assert_eq!(notes, json!([summary("NEW", 1_800_000_000_000), summary("OLD", 1_700_000_000_000)]));
    // CloudKit has milliseconds, the ledger whole seconds.
    let next = unseen(&store, vec![summary("KNOWN", 1_800_000_001_000)], world.now()).unwrap();
    assert_eq!(next["notes"][0]["id"], "KNOWN");
}

/// Every device has its own copy of a split-off note. A record of it means that it was changed elsewhere.
#[test]
fn a_split_off_note_on_the_disk_is_taken_in() {
    let world = World::new();
    world.edit(A, TYPED, "from a", 60);
    world.add(A, TYPED);
    let id = world.id(TYPED);
    sidecar::upsert(&sidecar_path(&world.file(A, TYPED)), json!({"splitFrom":"x"}).as_object().unwrap().clone()).unwrap();
    fs::write(world.file(B, TYPED), "mine").unwrap();
    touch(&world.file(B, TYPED), world.at(-300));
    let own = json!({"splitFrom":"x", "syncId":id});
    sidecar::upsert(&sidecar_path(&world.file(B, TYPED)), own.as_object().unwrap().clone()).unwrap();
    world.sync(A);
    world.set_trouble(Some(offline()));
    let summary = world.cloud.borrow().records[&id].summary(&id);
    assert_eq!(unseen(&world.store(B), vec![summary.clone()], world.now()).unwrap()["notes"], json!([summary]));
    assert_eq!(world.entry(B, &id).updated_at.timestamp(), 0);
    world.set_trouble(None);
    world.sync(B);
    world.assert_both(TYPED, "from a", Some("mine"));
}

// MARK: - The files of a record

#[test]
fn only_what_is_not_here_is_fetched() {
    let world = World::new();
    let id = world.seed(AUDIO);
    assert_eq!(world.cloud.borrow().asked, [0, 1]);
    world.edit_and_send(A, AUDIO, "from a", 60);
    world.sync(B);
    assert_eq!(world.cloud.borrow().asked, [1]);
    // Fields of a file that the record no longer has count for nothing.
    world.cloud.borrow_mut().records.get_mut(&id).unwrap().texts.insert("asset2RelativePath".into(), "Recordings/x.heic".into());
    world.edit_and_send(A, AUDIO, "again a", 90);
    world.sync(B);
    assert_eq!(world.cloud.borrow().asked, [1]);
}

/// Counted as taken in, the next upload would go over it.
#[test]
fn a_version_without_its_sidecar_is_not_taken_in() {
    let world = World::new();
    let id = world.seed(AUDIO);
    world.edit_and_send(A, AUDIO, "from a", 60);
    let before = world.entry(B, &id);
    let sidecar = world.cloud.borrow_mut().records.get_mut(&id).unwrap().assets.remove("asset1").unwrap();
    assert!(!world.download(B, false, true));
    assert_eq!(world.entry(B, &id), before);
    world.cloud.borrow_mut().records.get_mut(&id).unwrap().assets.insert("asset1".into(), sidecar);
    world.assert_both(AUDIO, "from a", None);
}

#[test]
fn a_save_between_the_head_and_the_files_is_asked_for_again() {
    let world = World::new();
    let id = world.seed(TYPED);
    world.edit_and_send(A, TYPED, "from a", 60);
    let store = world.store(B);
    let head = world.head(&id).unwrap().unwrap();
    let asked = files(&store, &head.summary, &head).unwrap();
    world.edit_and_send(A, TYPED, "later a", 90);
    let numbers: Vec<usize> = serde_json::from_value(asked["fetch"].clone()).unwrap();
    let (assets, tag) = world.fetch(&id, &numbers).unwrap();
    let receipt = asked["receipt"].as_str().unwrap();
    assert!(arrived(&store, receipt, &assets, tag.as_deref(), world.now()).is_err());
    assert_eq!(world.refined(B, TYPED), "base");
    // A note that has moved on is left alone, whatever comes for it.
    world.sync(B);
    assert_eq!(arrived(&store, receipt, &assets, head.summary.tag.as_deref(), world.now()), done(false));
    assert_eq!(files(&store, &head.summary, &head), done(false));
    assert_eq!(receive(&store, &head.summary, world.now()), done(false));
    world.assert_both(TYPED, "later a", None);
}

#[test]
fn a_record_that_was_deleted_meanwhile_or_says_nothing_of_its_files() {
    let world = World::new();
    let id = world.seed(AUDIO);
    let mut head = world.head(&id).unwrap().unwrap();
    let listed = head.summary.clone();
    head.summary.is_deleted = true;
    assert_eq!(files(&world.store(B), &listed, &head).unwrap(), json!({"deleted":true}));
    head.summary = Summary { tag: Some("other".into()), updated_at: listed.updated_at + 5000, ..listed.clone() };
    head.manifest = Some("{}".into());
    assert!(files(&world.store(B), &listed, &head).is_err());
    assert!(arrived(&world.store(B), "{}", &[], None, world.now()).is_err());
}

// MARK: - Everything at once

/// Repeatable, and good enough to choose what happens next.
struct Dice(u64);

impl Dice {
    fn roll(&mut self, sides: u64) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0 % sides
    }
}

/// Whatever two devices do in whatever order: they end the same, and no text written by hand is gone.
fn play(seed: u64, name: &'static str) {
    let world = World::new();
    world.seed(name);
    world.wait(100);
    let mut dice = Dice(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
    let mut steps: Vec<String> = Vec::new();
    let mut trashed: [Option<String>; 2] = [None, None];
    for step in 0..24 {
        world.wait(1 + dice.roll(20) as i64);
        let device = dice.roll(2) as usize;
        let there = world.exists(device, name);
        let text = format!("text {step}");
        let action = dice.roll(12);
        steps.push(format!("{step}: device {device}, action {action}, there {there}"));
        match action {
            0..=2 if there => world.rewrite(device, name, &text),
            // A typed note has no runs: what stands there is a copy of its text.
            3 if there && name == AUDIO => world.transcribe(device, name, &text, world.now()),
            4 if there => trashed[device] = Some(world.trash(device, name)),
            5 if !there => {
                if let Some(old) = trashed[device].take().filter(|old| world.store(device).trash_dir().join(old).exists()) {
                    world.restore(device, &old);
                }
            }
            6 => {
                let is_offline = world.cloud.borrow().trouble.is_some();
                world.set_trouble((!is_offline).then(offline));
            }
            7 => world.cloud.borrow_mut().loses_next_answer = true,
            8 if there => {
                // The other device saves, or this one's user writes, while a request is on its way.
                let slot = if dice.roll(2) == 0 { &world.during_fetch } else { &world.during_save };
                let writer = dice.roll(2) as usize;
                let hook = move |world: &World| {
                    if world.exists(writer, name) {
                        world.rewrite(writer, name, &text);
                        if writer != device {
                            world.add(writer, name);
                            world.upload(writer);
                        }
                    }
                };
                *slot.borrow_mut() = Some(Box::new(hook));
                world.sync(device);
                slot.borrow_mut().take();
            }
            9 => world.restart(device),
            10 => world.quick(device),
            _ => world.sync(device),
        }
    }
    world.set_trouble(None);
    world.cloud.borrow_mut().loses_next_answer = false;
    for _ in 0..3 {
        world.wait(5);
        world.sync(A);
        world.sync(B);
    }
    let story = || format!("seed {seed} {name}\n{}\n{}", steps.join("\n"), world.log.borrow().join("\n"));
    assert_eq!(world.exists(A, name), world.exists(B, name), "{}", story());
    let before = world.counts();
    world.pass(A, true, false);
    world.pass(B, true, false);
    assert_eq!(world.counts(), before, "{}", story());
    if world.exists(A, name) {
        assert_eq!(world.refined(A, name), world.refined(B, name), "{}", story());
        world.assert_equal(name, &story());
    }
    // Shown, in a history, or in a Trash.
    let mut found = String::new();
    for device in [A, B] {
        let store = world.store(device);
        for folder in [store.recordings_dir(), store.trash_dir(), store.base_dir().join("NoteHistory")] {
            for entry in fs::read_dir(folder).into_iter().flatten() {
                found += &String::from_utf8_lossy(&fs::read(entry.unwrap().path()).unwrap());
                found += "\n";
            }
        }
    }
    for text in world.written.borrow().iter() {
        assert!(found.contains(&format!("\"{text}\"")), "{text} is gone: {}", story());
    }
}

#[test]
fn two_devices_always_end_the_same_and_lose_no_text() {
    for seed in 1..=8 {
        play(seed, AUDIO);
        play(seed, TYPED);
    }
}

/// One device has `й` as one character, the other as two. The file is not sent again for that, and the path beside it has
/// to stay the one of the manifest.
#[test]
fn another_spelling_of_a_name_is_the_same_file() {
    let (one, two) = ("Чай.md", "Чаи\u{306}.md");
    let world = World::new();
    let id = world.seed(one);
    // Only the spelling changes.
    for (from, to) in [(one, two), ("Чай.meta.json", "Чаи\u{306}.meta.json")] {
        fs::rename(world.file(B, from), world.file(B, "x")).unwrap();
        fs::rename(world.file(B, "x"), world.file(B, to)).unwrap();
    }
    world.wait(300);
    // Later than the text of the other device, and not a text.
    sidecar::upsert(&sidecar_path(&world.file(B, two)), json!({"title":"t"}).as_object().unwrap().clone()).unwrap();
    touch(&sidecar_path(&world.file(B, two)), world.now());
    world.sync(B);
    let record = world.cloud.borrow().records[&id].clone();
    let path = &record.head(&id).manifest().unwrap().files[0].relative_path;
    assert_eq!((path.ends_with(two), &record.texts["asset0RelativePath"]), (true, path));

    fs::write(world.file(A, one), "written in the file").unwrap();
    touch(&world.file(A, one), world.at(120));
    world.quick(A);
    assert_eq!(fs::read_to_string(world.file(A, one)).unwrap(), "written in the file");
    world.sync(B);
    assert_eq!(fs::read_to_string(world.file(B, two)).unwrap(), "written in the file");
    world.assert_quiet();
}

/// The record still has the transcript and the text by hand: the few lines of a new sidecar must not go over them.
#[test]
fn a_note_that_lost_its_sidecar_gets_it_from_its_record() {
    for name in [AUDIO, TYPED] {
        let world = World::new();
        let id = world.seed(name);
        world.wait(200);
        world.transcribe(A, name, "words", world.now());
        world.sync(A);
        world.sync(B);
        assert_eq!(world.meta(B, name)["transcription"]["transcript"], "words");
        fs::remove_file(sidecar_path(&world.file(B, name))).unwrap();
        let queued = [(id.clone(), format!("Recordings/{name}"), world.now())];
        Ledger::with(&world.store(B), |ledger| ledger.enqueue(&queued, &[])).unwrap();
        world.wait(5);
        world.upload(B);
        world.sync(B);
        world.sync(A);
        for device in [A, B] {
            assert_eq!(world.refined(device, name), "base");
            assert_eq!(world.meta(device, name)["transcription"]["transcript"], "words");
        }
        world.assert_quiet();
    }
}
