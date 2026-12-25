//! What Swift put on the CloudKit record of a note, recorded once in `tests/swift_sync_upload.json`. An iPhone that still
//! runs a build with that code reads what is written here, so the fields have to be the same.

use std::{env, fs};
use std::process::Command;

use super::super::download::parity::{demand, manifest_of, moment, put_files, time};
use super::super::from_millis;
use chrono::Utc;

use super::*;

const CHILD: &str = "WIMM_SYNC_UPLOAD_CHILD";

fn names<T>(map: &Value, value: impl Fn(&Value) -> T) -> BTreeMap<String, T> {
    map.as_object().unwrap().iter().map(|(key, one)| (key.clone(), value(one))).collect()
}

fn text(value: &Value) -> String {
    value.as_str().unwrap().into()
}

/// The recorded record before the upload, as Swift hands it over now.
fn head(id: &str, fields: &Value) -> Head {
    let (texts, numbers) = (&fields["texts"], &fields["numbers"]);
    let count = numbers["assetCount"].as_u64().unwrap();
    Head {
        summary: Summary {
            id: id.into(),
            updated_at: fields["times"]["updatedAt"].as_i64().unwrap(),
            is_deleted: numbers["isDeleted"] != 0,
            tag: None,
        },
        manifest: texts["manifestJSON"].as_str().map(String::from),
        assets: (0..count).map(|index| texts[format!("asset{index}RelativePath")].as_str().map(String::from)).collect(),
    }
}

/// The record after `plan` was set on it.
fn record(before: &Value, plan: &Plan) -> Value {
    let empty = json!({"texts":{}, "numbers":{}, "times":{}, "assets":{}});
    let before = if before.is_null() { &empty } else { before };
    let mut texts = names(&before["texts"], text);
    texts.extend(plan.fields.texts.clone());
    let mut numbers = names(&before["numbers"], |number| number.as_i64().unwrap());
    numbers.extend(plan.fields.numbers.clone());
    let mut times = names(&before["times"], |time| time.as_i64().unwrap());
    times.extend(plan.fields.times.clone());
    let times: BTreeMap<_, _> = times.into_iter().map(|(key, millis)| {
        let shown = if moment(from_millis(millis)) == "<now>" { json!("<now>") } else { json!(millis) };
        (key, shown)
    }).collect();
    let mut assets = names(&before["assets"], text);
    assets.extend(plan.assets.iter().map(|asset| (asset.key.clone(), file_name(&asset.path))));
    with_manifest(json!({"texts":texts, "numbers":numbers, "times":times, "assets":assets}))
}

/// `manifestJSON` as what it says, not as its letters.
fn with_manifest(mut fields: Value) -> Value {
    let mut manifest: Value = serde_json::from_str(fields["texts"]["manifestJSON"].as_str().unwrap()).unwrap();
    let hide = |date: &mut Value| {
        let written = DateTime::parse_from_rfc3339(date.as_str().unwrap()).unwrap();
        if moment(written.to_utc()) == "<now>" {
            *date = json!("<now>");
        }
    };
    hide(&mut manifest["updatedAt"]);
    manifest["files"].as_array_mut().unwrap().iter_mut().for_each(|file| hide(&mut file["modifiedAt"]));
    fields["texts"]["manifestJSON"] = manifest;
    fields
}

fn file_name(path: &str) -> String {
    Path::new(path).file_name().unwrap().to_string_lossy().into_owned()
}

/// With the fractions of a second that are not written.
fn shown(manifest: &Manifest) -> Value {
    let mut shown = json!(manifest);
    shown["createdAt"] = moment(manifest.created_at);
    shown["updatedAt"] = moment(manifest.updated_at);
    for (file, listed) in shown["files"].as_array_mut().unwrap().iter_mut().zip(&manifest.files) {
        file["modifiedAt"] = moment(listed.modified_at);
    }
    shown
}

fn both(row: &Value) -> (Value, Value) {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::at(dir.path().canonicalize().unwrap());
    store.ensure_dirs().unwrap();
    fs::create_dir_all(store.base_dir().join("sync")).unwrap();
    fs::write(store.base_dir().join("sync/device_id.txt"), "recorder").unwrap();
    let id = row["manifest"]["syncId"].as_str().unwrap();
    let head = Some(&row["head"]).filter(|fields| !fields.is_null()).map(|fields| head(id, fields));
    let known = |file: &Path| {
        head.as_ref().map(|head| Entry::new(id, &store.relative_path(file), Status::Uploaded, head.summary.time()))
    };
    let now = Utc::now();

    let (plan, manifest) = if row["folder"].is_null() {
        // No folder makes these: their manifest is taken as it is.
        let manifest = manifest_of(&row["manifest"]);
        let paths = manifest.files.iter().map(|file| store.base_dir().join(&file.relative_path)).collect();
        let bundle = Bundle { manifest, paths };
        let file = store.recordings_dir().join("много.m4a");
        (filled(&store, &file, &bundle, known(&file).as_ref(), head.as_ref(), now), bundle.manifest)
    } else {
        put_files(&store, &row["folder"]);
        let file = store.recordings_dir().join(row["primary"].as_str().unwrap());
        let planned = save_plan(&store, &file, known(&file).as_ref(), head.as_ref(), now).unwrap();
        let Planned::Save(plan) = planned else { panic!("{}: not planned", row["name"]) };
        (plan, bundle::build(&store, &file, now).unwrap().manifest)
    };
    let sent: Vec<String> = plan.assets.iter().map(|asset| file_name(&asset.path)).collect();
    let ours = json!({"fields":record(&row["head"], &plan), "sent":sent, "manifest":shown(&manifest)});
    (ours, json!({"fields":with_manifest(row["fields"].clone()), "sent":row["sent"], "manifest":row["manifest"]}))
}

fn compare() {
    let recorded: Value = serde_json::from_str(include_str!("../../../tests/swift_sync_upload.json")).unwrap();
    let rows = recorded["uploads"].as_array().unwrap();
    assert_eq!(rows.len(), 26);
    let compared = rows.iter().map(|row| {
        let (ours, theirs) = both(row);
        (text(&row["name"]), ours, theirs)
    });
    demand("uploads", compared.collect());

    let stamps = recorded["stamps"].as_array().unwrap();
    assert_eq!(stamps.len(), 6);
    let compared = stamps.iter().enumerate().map(|(index, row)| {
        let answer = stamp(time(&row["now"]).unwrap(), time(&row["existing"]));
        (format!("stamps {index}"), moment(answer), row["answer"].clone())
    });
    demand("stamps", compared.collect());
}

/// In a process of its own: a note's name holds the time of the zone, and the zone is the process's.
#[test]
fn a_record_gets_what_swift_put_on_it() {
    if env::var_os(CHILD).is_some() {
        return compare();
    }
    let run = Command::new(env::current_exe().unwrap())
        .args(["sync::upload::parity::a_record_gets_what_swift_put_on_it", "--exact", "--nocapture"])
        .env("TZ", "Europe/Berlin")
        .env(CHILD, "1")
        .output()
        .unwrap();
    assert!(run.status.success(), "{}", String::from_utf8_lossy(&run.stderr));
    assert!(String::from_utf8_lossy(&run.stdout).contains("1 passed"), "the comparison did not run");
}
