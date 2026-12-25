//! Notes whose media is gone while their text is still in the sidecar become plain `{base}.txt` notes with one line that
//! says so. Without `apply` nothing is written, and the list is also how a loss is found out. With it only new files
//! appear: no sidecar is written and nothing is replaced.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fmt::Write as _;
use std::fs::{self, File, FileTimes};
use std::io::{self, Write as _};
use std::os::darwin::fs::FileTimesExt;
use std::path::Path;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use chrono::{DateTime, Local, Utc};
use serde_json::{json, Value};

use crate::evidence::{object, text, trimmed, Object};
use crate::family::Fault;
use crate::identity::{date_from_file_name, iso8601};
use crate::letters::nfc;
use crate::library::NoteKind;
use crate::sidecar;
use crate::store::{
    extension_lowercased, file_base, is_sidecar_name, preview_image_session_base, sidecar_base, strip_derived_audio_suffix, Store,
    TEXT_EXTENSIONS,
};
use crate::view::is_status;

/// A sidecar without its media whose text can be saved.
struct Candidate {
    base: String,
    sidecar: String,
    recorded: DateTime<Local>,
    seconds: Option<f64>,
    words: usize,
    links: usize,
    header: String,
    body: String,
}

/// Why a sidecar without its media stays as it is.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Reason {
    /// An older version kept the media in `{base}_Attach_*`: it is not lost.
    AttachSession,
    /// `{base}_micro` or `_mini` is still there.
    DerivedAudioOnly,
    /// It belongs to a screenshot of a note that is here.
    PreviewOfPresentNote,
    /// Not named by Wimm: somebody has to look at it.
    ForeignName,
    NoText,
}

const REASONS: [(Reason, &str); 5] = [
    (Reason::AttachSession, "attach-session"),
    (Reason::DerivedAudioOnly, "derived-audio-only"),
    (Reason::PreviewOfPresentNote, "preview-of-present-note"),
    (Reason::ForeignName, "non-wimm-name"),
    (Reason::NoText, "no-text"),
];

#[derive(Default)]
struct Report {
    candidates: Vec<Candidate>,
    /// Their names and how many words they have.
    skipped: BTreeMap<Reason, Vec<(String, usize)>>,
    scanned: usize,
    unreadable: Vec<String>,
    created: Vec<String>,
    /// A file of that name has appeared.
    taken: Vec<String>,
}

pub(crate) fn run(store: &Store, apply: bool) -> Result<Value, Fault> {
    let folder = store.recordings_dir();
    let mut report = scan(&folder).map_err(|error| match error.kind() {
        io::ErrorKind::NotFound => Fault::LibraryMissing,
        _ => Fault::LibraryUnreadable,
    })?;
    if apply {
        save(&folder, &mut report).map_err(|_| Fault::LibraryUnreadable)?;
    }
    Ok(json!({
        "text":summary(&report, apply, store.base_dir()),
        "report":markdown(&report, apply, store.base_dir(), Utc::now()),
        "candidates":report.candidates.iter().map(|candidate| &candidate.base).collect::<Vec<_>>(),
        "created":report.created,
        "taken":report.taken,
    }))
}

/// As `run` with `apply`, with `meanwhile` between the finding and the saving: the names created and those refused.
#[cfg(test)]
pub(crate) fn run_after(store: &Store, meanwhile: impl FnOnce()) -> (Vec<String>, Vec<String>) {
    let mut report = scan(&store.recordings_dir()).unwrap();
    meanwhile();
    save(&store.recordings_dir(), &mut report).unwrap();
    (report.created, report.taken)
}

// MARK: - Finding

fn scan(folder: &Path) -> io::Result<Report> {
    let mut names: Vec<String> = Vec::new();
    for entry in fs::read_dir(folder)? {
        let entry = entry?;
        let name = entry.file_name().to_string_lossy().into_owned();
        // A link to a folder is one too.
        if !name.starts_with('.') && !entry.path().is_dir() {
            names.push(name);
        }
    }
    names.sort();
    let (sidecars, media): (Vec<&String>, Vec<&String>) = names.iter().partition(|name| is_sidecar_name(name));
    // Compared in the joined spelling: a Mac finds a file by either, so media of the other one is not lost.
    let mut media: Vec<String> = media.into_iter().map(|name| nfc(name).into_owned()).collect();
    media.sort();
    let bases: HashSet<String> = media.iter().map(|name| file_base(Path::new(name))).collect();
    let mut sidecars: Vec<(String, &String)> =
        sidecars.into_iter().filter_map(|name| Some((sidecar_base(Path::new(name))?, name))).collect();
    sidecars.sort();

    let mut report = Report { scanned: sidecars.len(), ..Report::default() };
    let links = links(folder, &names);
    for (base, name) in sidecars {
        let joined = nfc(&base);
        if bases.contains(&*joined) {
            continue;
        }
        let Some(meta) = sidecar::read(&folder.join(name)) else {
            report.unreadable.push(name.clone());
            continue;
        };
        let body = body(&meta);
        let words = body.map_or(0, |body| body.split_whitespace().count());
        let candidate = match why_not(&joined, &media, &bases) {
            Some(reason) => Err(reason),
            None => match (recorded(&base), body) {
                (None, _) => Err(Reason::ForeignName),
                (_, None) => Err(Reason::NoText),
                (Some(recorded), Some(body)) => {
                    let seconds = seconds(&meta);
                    Ok(Candidate {
                        sidecar: name.clone(), recorded, seconds, words, links: links.get(&*joined).copied().unwrap_or(0),
                        header: header(seconds, recorded), body: body.to_string(), base: base.clone(),
                    })
                }
            },
        };
        match candidate {
            Ok(candidate) => report.candidates.push(candidate),
            Err(reason) => report.skipped.entry(reason).or_default().push((base, words)),
        }
    }
    Ok(report)
}

/// `media` is sorted, so the files that begin with `{base}_` stand together.
fn why_not(base: &str, media: &[String], bases: &HashSet<String>) -> Option<Reason> {
    let start = format!("{base}_");
    let from = media.partition_point(|name| name.as_str() < start.as_str());
    let session = media[from..].iter().take_while(|name| name.starts_with(&start));
    let is_derived = |name: &str| {
        let base = file_base(Path::new(name));
        NoteKind::of(Path::new(name)) == NoteKind::Audio && strip_derived_audio_suffix(&base) != base
    };
    if session.clone().any(|name| name[start.len()..].starts_with("Attach_")) {
        return Some(Reason::AttachSession);
    }
    if session.clone().any(|name| is_derived(name)) {
        return Some(Reason::DerivedAudioOnly);
    }
    let parent = preview_image_session_base(Path::new(&format!("{base}.heic")));
    parent.filter(|parent| parent != base && bases.contains(parent)).map(|_| Reason::PreviewOfPresentNote)
}

fn recorded(base: &str) -> Option<DateTime<Local>> {
    date_from_file_name(Path::new(&format!("{base}.txt"))).filter(|_| base.starts_with("Wimm_"))
}

fn body(meta: &Object) -> Option<&str> {
    let transcript = text(object(meta, "transcription"), "transcript").or(trimmed(meta.get("transcription")));
    transcript.or_else(|| text(object(meta, "document"), "text")).filter(|text| !is_status(text))
}

fn seconds(meta: &Object) -> Option<f64> {
    let measured = object(meta, "transcription").and_then(|run| run.get("audioDurationSec"));
    let stored = measured.or(meta.get("audioDurationSec")).or(meta.get("durationSec"));
    stored.and_then(Value::as_f64).filter(|seconds| *seconds > 0.0)
}

fn header(seconds: Option<f64>, recorded: DateTime<Local>) -> String {
    let when = recorded.format("записано %Y-%m-%d %H:%M");
    match seconds {
        Some(seconds) => format!("[Расшифровка утраченной аудиозаписи · {} · {when}]", duration(seconds)),
        None => format!("[Текст утраченного файла · {when}]"),
    }
}

fn duration(seconds: f64) -> String {
    let total = (seconds.round() as u64).max(1);
    match (total / 3600, total % 3600 / 60, total % 60) {
        (0, 0, seconds) => format!("{seconds} с"),
        (0, minutes, 0) => format!("{minutes} мин"),
        (0, minutes, seconds) => format!("{minutes} мин {seconds} с"),
        (hours, 0, _) => format!("{hours} ч"),
        (hours, minutes, _) => format!("{hours} ч {minutes} мин"),
    }
}

/// How often `[[a note]]` stands in the typed notes and sidecars, by the note's name without its extension.
fn links(folder: &Path, names: &[String]) -> HashMap<String, usize> {
    const NOTES: [&str; 5] = ["m4a", "caf", "wav", "mp3", "aac"];
    let mut counts = HashMap::new();
    for name in names {
        if !is_sidecar_name(name) && !TEXT_EXTENSIONS.contains(&extension_lowercased(Path::new(name)).as_str()) {
            continue;
        }
        let Some(text) = fs::read(folder.join(name)).ok().and_then(|bytes| String::from_utf8(bytes).ok()) else { continue };
        let mut rest = text.as_str();
        while let Some((target, after)) = rest.split_once("[[").and_then(|(_, rest)| rest.split_once("]]")) {
            rest = after;
            let target = target.split(['|', '#']).next().unwrap_or_default();
            let target = target.trim_end_matches('/').rsplit('/').next().unwrap_or_default();
            // A name with a line break is no link.
            let target = target.trim_matches([' ', '\t', '\u{A0}']);
            let path = Path::new(target);
            let end = extension_lowercased(path);
            let is_note = TEXT_EXTENSIONS.contains(&end.as_str()) || NOTES.contains(&end.as_str());
            let key = if is_note { file_base(path) } else { target.to_string() };
            if !key.is_empty() && key.chars().count() < 200 {
                *counts.entry(nfc(&key).into_owned()).or_default() += 1;
            }
        }
    }
    counts
}

// MARK: - Saving

fn save(folder: &Path, report: &mut Report) -> io::Result<()> {
    let names = fs::read_dir(folder)?.flatten().map(|entry| entry.file_name().to_string_lossy().into_owned());
    let bases: HashSet<String> = names.filter(|name| !is_sidecar_name(name)).map(|name| nfc(&file_base(Path::new(&name))).into_owned()).collect();
    for candidate in &report.candidates {
        let name = format!("{}.txt", candidate.base);
        if bases.contains(&*nfc(&candidate.base)) || create(folder, &name, candidate).is_err() {
            report.taken.push(candidate.base.clone());
        } else {
            report.created.push(name);
        }
    }
    Ok(())
}

/// The file is as old as its recording and has changed when its sidecar did: no pass takes it for news.
fn create(folder: &Path, name: &str, candidate: &Candidate) -> io::Result<()> {
    let path = folder.join(name);
    // Refuses a file that has appeared since the check.
    let mut file = File::create_new(&path)?;
    if let Err(error) = write!(file, "{}\n\n{}\n", candidate.header, candidate.body).and_then(|()| file.sync_all()) {
        // Half a text would pass for the note. The file is new and ours.
        let _ = fs::remove_file(&path);
        return Err(error);
    }
    let mut times = FileTimes::new().set_created(SystemTime::from(candidate.recorded));
    let changed = fs::metadata(folder.join(&candidate.sidecar)).and_then(|meta| meta.modified()).ok();
    if let Some(since) = changed.and_then(|changed| changed.duration_since(UNIX_EPOCH).ok()) {
        // Whole seconds: never later than the sidecar, whatever a volume keeps.
        times = times.set_modified(UNIX_EPOCH + Duration::from_secs(since.as_secs()));
    }
    // The text is saved; dates that cannot be set are no reason to take it back.
    let _ = file.set_times(times);
    Ok(())
}

// MARK: - Telling

/// Counts that both forms of the report give.
struct Totals {
    words: usize,
    timed: usize,
    hours: f64,
    linked: usize,
}

impl Totals {
    fn of(candidates: &[Candidate]) -> Totals {
        let seconds = || candidates.iter().filter_map(|candidate| candidate.seconds);
        Totals {
            words: candidates.iter().map(|candidate| candidate.words).sum(),
            timed: seconds().count(),
            // The sum of nothing is `-0.0`.
            hours: (seconds().sum::<f64>() + 0.0) / 3600.0,
            linked: candidates.iter().filter(|candidate| candidate.links > 0).count(),
        }
    }
}

/// What the command prints before it names the file of the report.
fn summary(report: &Report, applied: bool, library: &Path) -> String {
    let found = &report.candidates;
    let Totals { words, timed, hours, linked } = Totals::of(found);
    let mut lines = vec![
        if applied { format!("APPLIED to {}", library.display()) } else { format!("DRY RUN (nothing changed) on {}", library.display()) },
        format!("Sidecars scanned: {}; parse errors: {}", report.scanned, report.unreadable.len()),
        "base\tduration\twords\tlinks\theader".to_string(),
    ];
    lines.extend(found.iter().map(|Candidate { base, seconds, words, links, header, .. }| {
        let duration = seconds.map_or("-".to_string(), |seconds| format!("{}s", seconds.round()));
        format!("{base}\t{duration}\t{words}\t{links}\t{header}")
    }));
    lines.push(format!(
        "Candidates: {}, {words} words; known duration {timed} ({hours:.1} h); with incoming links {linked}", found.len()
    ));
    lines.extend(REASONS.iter().map(|(reason, name)| {
        let rows = report.skipped.get(reason).map(Vec::as_slice).unwrap_or_default();
        format!("Not converted, {name}: {} ({} words)", rows.len(), rows.iter().map(|(_, words)| words).sum::<usize>())
    }));
    if applied {
        lines.push(format!("Created: {}; refused (file exists): {}", report.created.len(), report.taken.len()));
    }
    lines.join("\n")
}

fn markdown(report: &Report, applied: bool, library: &Path, now: DateTime<Utc>) -> String {
    let found = &report.candidates;
    let Totals { words, timed, hours, linked } = Totals::of(found);
    let mut out = format!(
        "# lost-to-text {} {}\n\nLibrary: `{}`\n\nSidecars scanned: {}; parse errors: {}\n\n\
         ## Candidates (would become `{{base}}.txt`)\n\n\
         {} notes, {words} words; {timed} with a known duration ({hours:.1} h); {linked} with incoming `[[links]]`.\n\n\
         | base | duration | words | links | header |\n|---|---|---|---|---|\n",
        if applied { "APPLY" } else { "dry run" }, iso8601(now), library.display(), report.scanned, report.unreadable.len(), found.len(),
    );
    // Writing into a string cannot fail.
    for Candidate { base, seconds, words, links, header, .. } in found {
        let _ = writeln!(out, "| {base} | {} | {words} | {links} | {header} |", seconds.map_or("-".to_string(), duration));
    }
    out.push('\n');
    let mut section = |title: String, rows: Vec<String>| {
        let _ = write!(out, "## {title}\n\n");
        rows.iter().for_each(|row| { let _ = writeln!(out, "- {row}"); });
        out.push('\n');
    };
    for (reason, name) in REASONS {
        let rows = report.skipped.get(&reason).map(Vec::as_slice).unwrap_or_default();
        section(format!("Not converted: {name} ({})", rows.len()), rows.iter().map(|(base, words)| format!("{base} ({words} words)")).collect());
    }
    if !report.unreadable.is_empty() {
        section(format!("Unreadable sidecars ({})", report.unreadable.len()), report.unreadable.clone());
    }
    if applied {
        let folder = library.join("Recordings");
        let created = report.created.iter().map(|name| folder.join(name).display().to_string()).collect();
        section(format!("Created ({}) — undo = delete these files", report.created.len()), created);
        section(format!("Refused: a file with that base exists ({})", report.taken.len()), report.taken.clone());
    }
    // The last of the lines ends the text without a line break of its own.
    out.pop();
    out
}

#[cfg(test)]
mod tests;
