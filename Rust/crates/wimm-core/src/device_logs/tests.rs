//! An iPhone and a Mac with invented logs, and an iCloud in memory.
use super::*;
use chrono::TimeZone;

const TODAY: &str = "events_2026-11-19.jsonl";

struct World {
    dir: tempfile::TempDir,
    phone: Store,
    mac: Store,
    /// `manifestJSON` by record name.
    records: HashMap<String, String>,
    assets: HashMap<String, Vec<u8>>,
    /// Names of the files sent, one after another.
    sent: Vec<String>,
    /// A save that iCloud refuses.
    refuses: Option<&'static str>,
}

fn noon() -> Time {
    Local.with_ymd_and_hms(2026, 11, 19, 12, 0, 0).unwrap().to_utc()
}

fn after(minutes: i64) -> Time {
    noon() + TimeDelta::minutes(minutes)
}

fn write(file: &Path, bytes: impl AsRef<[u8]>) {
    make_parent(file).unwrap();
    fs::write(file, bytes).unwrap();
}

fn names(files: &Value) -> Vec<String> {
    files.as_array().into_iter().flatten().map(|file| file["name"].as_str().unwrap().to_string()).collect()
}

impl World {
    fn new() -> World {
        let dir = tempfile::tempdir().unwrap();
        let (phone, mac) = (Store::at(dir.path().join("phone")), Store::at(dir.path().join("mac")));
        write(&phone.base_dir().join("sync/device_id.txt"), "phone-1\n");
        write(&mac.base_dir().join("sync/device_id.txt"), "mac-1");
        World { dir, phone, mac, records: HashMap::new(), assets: HashMap::new(), sent: Vec::new(), refuses: None }
    }

    fn log(&self, name: &str, text: &str) {
        write(&self.phone.base_dir().join("logs/events").join(name), text);
    }

    fn copy(&self, name: &str) -> PathBuf {
        copies(&self.mac).join(label("phone-1")).join(name)
    }

    fn plan(&self, store: &Store, force: bool, now: Time, make: fn(&Store, &Asked, Time) -> Result<Value, String>) -> Value {
        let mut asked = Asked { force, ..Asked::default() };
        loop {
            let answer = make(store, &asked, now).unwrap();
            let Some(wanted) = answer["fetch"].as_array() else { return answer };
            for name in wanted.iter().map(|name| name.as_str().unwrap()) {
                assert!(asked.records.insert(name.into(), self.records.get(name).cloned()).is_none(), "asked for twice");
            }
        }
    }

    fn save(&mut self, record: &Value) -> bool {
        let name = record["record"].as_str().unwrap();
        if self.refuses.is_some_and(|refused| name.contains(refused)) {
            return false;
        }
        self.records.insert(name.into(), record["fields"]["texts"]["manifestJSON"].as_str().unwrap().into());
        for asset in record["assets"].as_array().unwrap() {
            assert_eq!(asset["key"], "asset0");
            self.assets.insert(name.into(), fs::read(asset["path"].as_str().unwrap()).unwrap());
        }
        true
    }

    fn carry_out(&mut self, plan: &Value) -> bool {
        for file in plan["files"].as_array().unwrap() {
            if !self.save(file) {
                return false;
            }
            self.sent.push(file["name"].as_str().unwrap().into());
        }
        for name in plan["delete"].as_array().unwrap() {
            self.records.remove(name.as_str().unwrap());
            self.assets.remove(name.as_str().unwrap());
        }
        if !self.save(&plan["index"]) {
            return false;
        }
        if plan["register"] == true {
            let answer = register(&self.phone, self.records.get(DEVICES).map(String::as_str), noon()).unwrap();
            return answer["nothing"] == true || self.save(&answer["save"]);
        }
        true
    }

    /// Names of the files sent this time.
    fn upload(&mut self, force: bool, now: Time) -> Vec<String> {
        let plan = self.plan(&self.phone, force, now, upload_plan);
        if plan["nothing"] == true {
            return Vec::new();
        }
        let is_done = self.carry_out(&plan);
        uploaded(&self.phone, plan["receipt"].as_str().unwrap(), is_done).unwrap();
        for file in plan["files"].as_array().unwrap() {
            assert!(!Path::new(file["assets"][0]["path"].as_str().unwrap()).exists(), "the temporary file is gone");
        }
        if is_done { names(&plan["files"]) } else { Vec::new() }
    }

    /// Paths of the copies written this time.
    fn collect(&self) -> Vec<PathBuf> {
        let plan = self.plan(&self.mac, true, noon(), collect_plan);
        let asset = self.dir.path().join("asset");
        let copied = |file: &Value| {
            fs::write(&asset, &self.assets[file["record"].as_str().unwrap()]).unwrap();
            PathBuf::from(collected(&self.mac, file["receipt"].as_str().unwrap(), &asset).unwrap()["path"].as_str().unwrap())
        };
        plan["files"].as_array().into_iter().flatten().map(copied).collect()
    }

    fn index(&self) -> Index {
        Index::parse(&self.records["wimm-logs-index-phone-1"]).unwrap()
    }

    /// The app is started anew.
    fn relaunch(&self) {
        locked(&RUNS).remove(&(self.phone.base_dir().to_path_buf(), "upload"));
    }
}

#[test]
fn sends_recent_days_and_only_what_changed() {
    let mut world = World::new();
    world.log(TODAY, "{\"a\":1}\n");
    world.log("events_2026-11-17.1.jsonl", "{\"b\":2}\n");
    world.log("events_2026-11-16.jsonl", "{\"old\":true}\n");
    world.log("events_2026-11-18.jsonl", "");
    world.log("notes.txt", "not a log");
    assert_eq!(world.upload(true, noon()), ["events_2026-11-17.1.jsonl", TODAY]);
    assert_eq!(world.records[DEVICES], "[\"phone-1\"]");
    assert_eq!(world.upload(true, noon()), [""; 0]);
    world.log(TODAY, "{\"a\":1}\n{\"a\":2}\n");
    assert_eq!(world.upload(true, noon()), [TODAY]);
    assert_eq!(world.index().files.len(), 2);
}

#[test]
fn a_record_carries_what_older_builds_read() {
    let world = World::new();
    world.log(TODAY, "{\"a\":1}\n");
    let plan = world.plan(&world.phone, false, noon(), upload_plan);
    let (file, index) = (&plan["files"][0], &plan["index"]);
    assert_eq!(file["record"], format!("wimm-logs-file-phone-1-{TODAY}"));
    assert_eq!(file["fields"], json!({
        "texts":{"prefix":"device-logs", "originDeviceId":"phone-1", "manifestJSON":"{}", "asset0Name":TODAY},
        "numbers":{"schemaVersion":1}, "times":{"createdAt":noon().timestamp_millis()},
    }));
    assert_eq!((&file["bytes"], &file["sha256"]), (&json!(8), &json!(digest(b"{\"a\":1}\n"))));
    assert_eq!(index["record"], "wimm-logs-index-phone-1");
    let manifest: Value = serde_json::from_str(index["fields"]["texts"]["manifestJSON"].as_str().unwrap()).unwrap();
    assert_eq!(manifest, json!({"kind":"deviceLogIndex", "version":1, "deviceID":"phone-1", "deviceLabel":label("phone-1"), "files":[
        {"name":TODAY, "sha256":digest(b"{\"a\":1}\n"), "byteCount":8, "uploadedAt":crate::identity::iso8601(noon())},
    ]}));
    uploaded(&world.phone, plan["receipt"].as_str().unwrap(), true).unwrap();
    let kept: Value = serde_json::from_slice(&fs::read(Index::file(&world.phone)).unwrap()).unwrap();
    assert_eq!(kept, manifest);
}

#[test]
fn a_run_that_failed_is_not_recorded() {
    let mut world = World::new();
    world.log(TODAY, "{\"a\":1}\n");
    for refused in ["wimm-logs-file", "wimm-logs-index", DEVICES] {
        world.refuses = Some(refused);
        assert!(world.upload(true, noon()).is_empty());
        assert!(!Index::file(&world.phone).exists());
        // The interval counts from the failed run too.
        assert!(world.plan(&world.phone, false, after(29), upload_plan)["nothing"] == true);
    }
    world.refuses = None;
    // The index got through, so the file is known to be there; the device still has to be listed.
    assert!(world.upload(false, after(30)).is_empty());
    assert_eq!(world.records[DEVICES], "[\"phone-1\"]");
    assert!(Index::file(&world.phone).exists());
}

#[test]
fn a_lost_record_is_taken_from_icloud() {
    let mut world = World::new();
    world.log(TODAY, "{\"a\":1}\n");
    world.upload(true, noon());
    fs::remove_file(Index::file(&world.phone)).unwrap();
    assert!(world.upload(true, noon()).is_empty());
    assert_eq!(world.sent.len(), 1);
    assert_eq!(Index::published(&world.phone), Some(world.index()));
}

#[test]
fn expired_files_leave_icloud() {
    let mut world = World::new();
    let old = |name: &str| Sent { name: name.into(), sha256: "s".into(), byte_count: 1, uploaded_at: noon() };
    let files = ["events_2026-10-01.jsonl", "events_2026-11-05.jsonl", "events_2026-11-06.jsonl", "strange"].map(old).to_vec();
    let index = Index { kind: KIND.into(), version: 1, device_id: "phone-1".into(), device_label: "x".into(), files };
    world.records.insert(index_record("phone-1"), index.text());
    world.log(TODAY, "{\"a\":1}\n");
    let plan = world.plan(&world.phone, true, noon(), upload_plan);
    let expired = ["events_2026-10-01.jsonl", "events_2026-11-05.jsonl", "strange"].map(|name| format!("wimm-logs-file-phone-1-{name}"));
    assert_eq!(plan["delete"], json!(expired));
    assert!(world.carry_out(&plan));
    uploaded(&world.phone, plan["receipt"].as_str().unwrap(), true).unwrap();
    let left: Vec<String> = world.index().files.into_iter().map(|file| file.name).collect();
    assert_eq!(left, ["events_2026-11-06.jsonl", TODAY]);
    assert_eq!(world.index().device_label, "x");
}

#[test]
fn runs_are_half_an_hour_apart() {
    let mut world = World::new();
    world.log(TODAY, "{\"a\":1}\n");
    assert_eq!(world.upload(false, noon()).len(), 1);
    world.log(TODAY, "{\"a\":2}\n");
    assert!(world.upload(false, after(10)).is_empty());
    // After a new start, what was last sent holds it off.
    world.relaunch();
    assert!(world.upload(false, after(10)).is_empty());
    assert_eq!(world.upload(true, after(10)).len(), 1);
    world.log(TODAY, "{\"a\":3}\n");
    assert!(world.upload(false, after(39)).is_empty());
    assert_eq!(world.upload(false, after(41)).len(), 1);

    assert_eq!(world.plan(&world.mac, false, noon(), collect_plan)["files"].as_array().unwrap().len(), 1);
    assert_eq!(world.plan(&world.mac, false, after(29), collect_plan)["nothing"], true);
    assert_eq!(world.plan(&world.mac, false, after(30), collect_plan)["files"].as_array().unwrap().len(), 1);
}

#[test]
fn a_time_ahead_holds_nothing_off() {
    assert!(is_recent(noon(), after(1)));
    assert!(!is_recent(noon(), after(30)));
    assert!(!is_recent(after(1), noon()));
}

#[test]
fn the_mac_collects_copies() {
    let mut world = World::new();
    let text = "{\"event\":\"recording.saved\"}\n".repeat(200);
    world.log(TODAY, &text);
    world.upload(true, noon());
    assert!(world.assets[&file_record("phone-1", TODAY)].len() < text.len());
    // The Mac itself is on the list, and a device whose index is gone.
    world.records.insert(DEVICES.into(), "[\"mac-1\",\"phone-1\",\"gone\"]".into());
    assert_eq!(world.collect(), [world.copy(TODAY)]);
    assert_eq!(fs::read_to_string(world.copy(TODAY)).unwrap(), text);
    assert!(world.collect().is_empty());
    // What left iCloud stays here.
    let empty = Index { files: Vec::new(), ..world.index() };
    world.records.insert(index_record("phone-1"), empty.text());
    assert!(world.collect().is_empty());
    assert!(world.copy(TODAY).exists());
}

#[test]
fn a_copy_is_read_again_only_when_it_changed() {
    let mut world = World::new();
    world.log(TODAY, "{\"a\":1}\n");
    world.upload(true, noon());
    world.collect();
    assert!(world.collect().is_empty());
    // Another text under the same stamp is not noticed: the file was not read.
    let copy = world.copy(TODAY);
    let time = fs::metadata(&copy).unwrap().modified().unwrap();
    fs::write(&copy, "{\"a\":7}\n").unwrap();
    fs::File::options().write(true).open(&copy).unwrap().set_modified(time).unwrap();
    assert!(world.collect().is_empty());
    fs::write(&copy, "{\"edited\":true}\n").unwrap();
    assert_eq!(world.collect().len(), 1);
    assert_eq!(fs::read_to_string(&copy).unwrap(), "{\"a\":1}\n");
}

#[test]
fn a_damaged_file_replaces_nothing() {
    let world = World::new();
    write(&world.copy(TODAY), "good");
    let asset = world.dir.path().join("asset");
    write(&asset, "not compressed");
    let receipt = format!("{}/{TODAY}", label("phone-1"));
    assert!(collected(&world.mac, &receipt, &asset).is_err());
    assert_eq!(fs::read_to_string(world.copy(TODAY)).unwrap(), "good");
    write(&asset, deflated(b"x").unwrap());
    assert_eq!(collected(&world.mac, "../../up", &asset).unwrap()["path"], json!(copies(&world.mac).join("device/_up")));
}

#[test]
fn the_list_of_devices_is_added_to() {
    let world = World::new();
    let list = |known| register(&world.phone, known, noon()).unwrap();
    assert_eq!(list(Some("[\"a\",\"phone-1\"]")), json!({"nothing":true}));
    let fields = &list(Some("[\"a\"]"))["save"]["fields"];
    assert_eq!(*fields, json!({"texts":{"manifestJSON":"[\"a\",\"phone-1\"]"}, "numbers":{}, "times":{}}));
    assert_eq!(list(Some(""))["save"]["fields"]["texts"]["manifestJSON"], "[\"phone-1\"]");
    let new = &list(None)["save"];
    assert_eq!((&new["record"], &new["fields"]["texts"]["prefix"]), (&json!(DEVICES), &json!("device-logs")));
}

#[test]
fn names_are_safe_and_days_are_read() {
    let names = [("iPhone17,1-3F2A9C1B", "iPhone17,1-3F2A9C1B"), ("..", "device"), ("", "device"), ("../a b", "_a_b"), ("Маяк é.", "Маяк_é")];
    for (raw, safe) in names {
        assert_eq!(safe_name(raw), safe);
    }
    assert_eq!(day("events_2026-11-19.2.jsonl"), NaiveDate::from_ymd_opt(2026, 11, 19));
    let others = ["events_2026-11-19.txt", "events_2026-13-19.jsonl", "events_+026-11-19.jsonl", "events_.jsonl", "2026-11-19.jsonl", "events_ééééé.jsonl"];
    for name in others {
        assert_eq!(day(name), None);
    }
}

#[test]
fn a_device_gets_one_id() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::at(dir.path());
    let id = device_id(&store).unwrap();
    assert_eq!((id.len(), device_id(&store).unwrap()), (36, id));
}

/// Made with `NSData.compressed(using: .zlib)`, as older builds send it.
#[test]
fn reads_what_swift_compressed() {
    let packed = "edc9b10980301000c0de317e0007701b314fb08910254d7077d7b0b86b6f468e6c4f6cd1f3b87a395b5def7d64897799ce39e79c73ce39e79c73ce39e77e7b1f";
    let packed: Vec<u8> = (0..packed.len()).step_by(2).map(|at| u8::from_str_radix(&packed[at..at + 2], 16).unwrap()).collect();
    let text = "{\"event\":\"recording.saved\"}\n".repeat(200).into_bytes();
    assert_eq!(inflated(&packed, MOST), Some(text.clone()));
    assert_eq!(deflated(&text).unwrap(), packed);
}
