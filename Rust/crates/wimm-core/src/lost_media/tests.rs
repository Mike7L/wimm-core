use super::*;

const LOST: &str = "Wimm_2026-01-14_09-12-03_ABCD1234";

struct Lib {
    _dir: tempfile::TempDir,
    store: Store,
}

fn library() -> Lib {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::at(dir.path().canonicalize().unwrap());
    store.ensure_dirs().unwrap();
    let folder = store.recordings_dir();
    let sidecar = |base: &str, meta: Value| fs::write(folder.join(format!("{base}.meta.json")), meta.to_string()).unwrap();
    let file = |name: &str, text: &str| fs::write(folder.join(name), text).unwrap();
    let said = |text: &str| json!({"transcription":{"transcript":text}});
    sidecar(LOST, json!({"transcription":{"transcript":" сказанное слово ", "audioDurationSec":412.4}, "noteCard":{"title":"T"}}));
    file("Wimm_2026-01-15_10-00-00_EEEE0000.txt", &format!("see [[{LOST}]] and [[{LOST}.m4a|alias]] and [[other#x]]"));
    sidecar("Wimm_2026-01-14_10-00-00_PRESENT0", said("here"));
    file("Wimm_2026-01-14_10-00-00_PRESENT0.m4a", "x");
    sidecar("Wimm_2026-01-14_11-00-00_LEGACY00", json!({"transcription":"iphone text"}));
    sidecar("Wimm_2026-01-14_12-00-00_ATTACH00", said("t"));
    file("Wimm_2026-01-14_12-00-00_ATTACH00_Attach_1.jpg", "x");
    sidecar("Wimm_2026-01-14_13-00-00_MICRO000", said("t"));
    file("Wimm_2026-01-14_13-00-00_MICRO000_micro.m4a", "x");
    sidecar("Scan 2020", said("t"));
    sidecar("Wimm_2026-01-14_14-00-00_EMPTY000", said("  "));
    sidecar("Wimm_2026-01-14_15-00-00_FAILED00", said("Transcription failed (err: unknown)"));
    // The sidecar of a living note's screenshot, whose reading failed.
    file("Wimm_2026-01-14_16-00-00.m4a", "x");
    sidecar("Wimm_2026-01-14_16-00-00", said("t"));
    sidecar("Wimm_2026-01-14_16-00-00_screen1", said("Import transcription failed (decode: Failed to open PDF)"));
    Lib { _dir: dir, store }
}

fn snapshot(store: &Store) -> BTreeMap<String, Vec<u8>> {
    let files = fs::read_dir(store.recordings_dir()).unwrap().flatten();
    files.map(|entry| (entry.file_name().into_string().unwrap(), fs::read(entry.path()).unwrap())).collect()
}

#[test]
fn a_dry_run_lists_candidates_and_groups_and_writes_nothing() {
    let lib = library();
    let before = snapshot(&lib.store);
    let answer = run(&lib.store, false).unwrap();
    assert_eq!(snapshot(&lib.store), before);
    assert_eq!(answer["candidates"], json!([LOST, "Wimm_2026-01-14_11-00-00_LEGACY00"]));
    let library = lib.store.base_dir().display();
    assert_eq!(answer["text"], format!("\
DRY RUN (nothing changed) on {library}
Sidecars scanned: 10; parse errors: 0
base\tduration\twords\tlinks\theader
{LOST}\t412s\t2\t2\t[Расшифровка утраченной аудиозаписи · 6 мин 52 с · записано 2026-01-14 09:12]
Wimm_2026-01-14_11-00-00_LEGACY00\t-\t2\t0\t[Текст утраченного файла · записано 2026-01-14 11:00]
Candidates: 2, 4 words; known duration 1 (0.1 h); with incoming links 1
Not converted, attach-session: 1 (1 words)
Not converted, derived-audio-only: 1 (1 words)
Not converted, preview-of-present-note: 1 (0 words)
Not converted, non-wimm-name: 1 (1 words)
Not converted, no-text: 2 (0 words)"));

    let report = markdown(&scan(&lib.store.recordings_dir()).unwrap(), false, lib.store.base_dir(), DateTime::UNIX_EPOCH);
    assert_eq!(report, format!("\
# lost-to-text dry run 1970-01-01T00:00:00Z

Library: `{library}`

Sidecars scanned: 10; parse errors: 0

## Candidates (would become `{{base}}.txt`)

2 notes, 4 words; 1 with a known duration (0.1 h); 1 with incoming `[[links]]`.

| base | duration | words | links | header |
|---|---|---|---|---|
| {LOST} | 6 мин 52 с | 2 | 2 | [Расшифровка утраченной аудиозаписи · 6 мин 52 с · записано 2026-01-14 09:12] |
| Wimm_2026-01-14_11-00-00_LEGACY00 | - | 2 | 0 | [Текст утраченного файла · записано 2026-01-14 11:00] |

## Not converted: attach-session (1)

- Wimm_2026-01-14_12-00-00_ATTACH00 (1 words)

## Not converted: derived-audio-only (1)

- Wimm_2026-01-14_13-00-00_MICRO000 (1 words)

## Not converted: preview-of-present-note (1)

- Wimm_2026-01-14_16-00-00_screen1 (0 words)

## Not converted: non-wimm-name (1)

- Scan 2020 (1 words)

## Not converted: no-text (2)

- Wimm_2026-01-14_14-00-00_EMPTY000 (0 words)
- Wimm_2026-01-14_15-00-00_FAILED00 (0 words)
"));
}

#[test]
fn apply_creates_only_text_files_and_never_overwrites() {
    let lib = library();
    let folder = lib.store.recordings_dir();
    let mut report = scan(&folder).unwrap();
    // It appears after the list was made.
    fs::write(folder.join("Wimm_2026-01-14_11-00-00_LEGACY00.txt"), "typed by hand").unwrap();
    let before = snapshot(&lib.store);
    save(&folder, &mut report).unwrap();
    let name = format!("{LOST}.txt");
    assert_eq!((&report.created, &report.taken), (&vec![name.clone()], &vec!["Wimm_2026-01-14_11-00-00_LEGACY00".to_string()]));

    let mut after = snapshot(&lib.store);
    let text = after.remove(&name).unwrap();
    assert_eq!(after, before);
    assert_eq!(String::from_utf8(text).unwrap(), "[Расшифровка утраченной аудиозаписи · 6 мин 52 с · записано 2026-01-14 09:12]\n\nсказанное слово\n");
    let [file, sidecar] = [name, format!("{LOST}.meta.json")].map(|name| fs::metadata(folder.join(name)).unwrap());
    assert!(file.modified().unwrap() <= sidecar.modified().unwrap());
    assert_eq!(file.created().unwrap(), SystemTime::from(report.candidates[0].recorded));

    let again = run(&lib.store, true).unwrap();
    assert_eq!((&again["candidates"], &again["created"]), (&json!([]), &json!([])));
}

#[test]
fn an_applied_report_says_what_was_done() {
    let lib = library();
    fs::write(lib.store.recordings_dir().join("broken.meta.json"), "{").unwrap();
    let answer = run(&lib.store, true).unwrap();
    assert_eq!(answer["created"], json!([format!("{LOST}.txt"), "Wimm_2026-01-14_11-00-00_LEGACY00.txt"]));
    let [text, report] = ["text", "report"].map(|key| answer[key].as_str().unwrap());
    assert!(text.starts_with("APPLIED to ") && text.ends_with("\nCreated: 2; refused (file exists): 0"), "{text}");
    let folder = lib.store.recordings_dir();
    assert!(report.ends_with(&format!("\
## Unreadable sidecars (1)

- broken.meta.json

## Created (2) — undo = delete these files

- {0}/{LOST}.txt
- {0}/Wimm_2026-01-14_11-00-00_LEGACY00.txt

## Refused: a file with that base exists (0)

", folder.display())), "{report}");
}

#[test]
fn a_duration_is_told_in_words() {
    assert_eq!([42.0, 412.4, 3900.0, 7200.0, 0.2].map(duration), ["42 с", "6 мин 52 с", "1 ч 5 мин", "2 ч", "1 с"]);
}

/// A Mac finds a file by either spelling of its name, and so did Swift.
#[test]
fn media_spelled_the_other_way_is_not_lost() {
    let lib = library();
    let folder = lib.store.recordings_dir();
    let base = "Wimm_2026-01-14_17-00-00_ча";
    fs::write(folder.join(format!("{base}и\u{306}.m4a")), "x").unwrap();
    fs::write(folder.join(format!("{base}й.meta.json")), r#"{"transcription":"есть"}"#).unwrap();
    fs::write(folder.join(format!("{base}й_a.meta.json")), r#"{"transcription":"есть"}"#).unwrap();
    fs::write(folder.join(format!("{base}и\u{306}_a_mini.m4a")), "x").unwrap();
    let answer = run(&lib.store, true).unwrap();
    assert_eq!(answer["created"], json!([format!("{LOST}.txt"), "Wimm_2026-01-14_11-00-00_LEGACY00.txt"]));
}
