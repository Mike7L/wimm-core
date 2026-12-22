//! Literal recall over the library: search, recent notes, one note in full.
//! A rebuild-free linear scan, as in the Swift apps; no index.

use std::sync::Arc;

use chrono::{DateTime, Local, NaiveDate, NaiveDateTime, TimeZone};

use crate::letters::compose;
use crate::library::{awaits_transcript, Note, NoteKind};

/// Default cap on a note's text in `render_note` without `full`.
pub const MAX_NOTE_CHARS: usize = 20_000;

#[derive(Debug, Clone, Default)]
pub struct Window {
    pub since: Option<DateTime<Local>>,
    pub until: Option<DateTime<Local>>,
    pub updated_since: Option<DateTime<Local>>,
}

impl Window {
    fn contains(&self, note: &Note) -> bool {
        self.since.is_none_or(|since| note.date >= since)
            && self.until.is_none_or(|until| note.date < until)
            && self.updated_since.is_none_or(|updated| note.updated >= updated)
    }
}

pub struct Page<T> {
    pub items: Vec<T>,
    pub total: usize,
}

pub struct Hit {
    pub note: Arc<Note>,
    pub snippet: String,
}

// MARK: - Search

/// Lowercased words; `ё` reads as `е`.
fn words(text: &str) -> impl Iterator<Item = String> + '_ {
    text.split(|c: char| !c.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .map(|word| word.to_lowercase().replace('ё', "е"))
}

/// Drops a word ending so `подписка` finds `подписку`: up to two trailing
/// vowels (or `ь`/`й`) of a Russian word, a plural `s` of a Latin one.
pub fn stem(word: &str) -> String {
    let letters: Vec<char> = word.chars().collect();
    if letters.len() < 5 {
        return word.to_string();
    }
    if letters.iter().any(|c| ('а'..='я').contains(c)) {
        let mut cut = letters.len();
        while cut > 4 && letters.len() - cut < 2 && "аеиоуыэюяьй".contains(letters[cut - 1]) {
            cut -= 1;
        }
        return letters[..cut].iter().collect();
    }
    if letters[letters.len() - 1] == 's' && letters[letters.len() - 2] != 's' {
        return letters[..letters.len() - 1].iter().collect();
    }
    word.to_string()
}

fn query_stems(query: &str) -> Vec<String> {
    words(&compose(query)).map(|word| stem(&word)).collect()
}

fn folded(text: &str) -> String {
    compose(text).chars().flat_map(char::to_lowercase).map(|c| if c == 'ё' { 'е' } else { c }).collect()
}

struct FoldedText {
    title: String,
    summary: String,
    body: String,
    ocr: Option<String>,
    live: Option<String>,
}

impl FoldedText {
    fn new(note: &Note) -> Self {
        Self {
            title: folded(note.title.as_deref().unwrap_or_default()),
            summary: folded(note.summary.as_deref().unwrap_or_default()),
            body: folded(&note.text),
            ocr: note.ocr_text.as_deref().map(folded),
            live: note.live_text.as_deref().map(folded),
        }
    }
}

// Keep the folded text with its immutable note version. Snapshots can
// outlive the cache and share unchanged versions across exchanges.
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub(crate) struct SearchEntry {
    pub(crate) note: Arc<Note>,
    folded: Arc<std::sync::OnceLock<FoldedText>>,
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
impl SearchEntry {
    pub(crate) fn new(note: Note) -> Self {
        Self { note: Arc::new(note), folded: Arc::default() }
    }
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
pub(crate) struct SearchSnapshot {
    /// Files of the library that could not be read.
    pub(crate) failed: usize,
    notes: Vec<Arc<Note>>,
    cache: Vec<Arc<std::sync::OnceLock<FoldedText>>>,
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
impl SearchSnapshot {
    pub(crate) fn new(mut entries: Vec<Arc<SearchEntry>>, failed: usize) -> Self {
        // recent() expects descending dates. Equal timestamps must paginate
        // in the same ID order as keyword hits, independent of hash-map order.
        entries.sort_unstable_by(|a, b| b.note.date.cmp(&a.note.date)
            .then_with(|| a.note.id.cmp(&b.note.id)));
        let (notes, cache) = entries.into_iter()
            .map(|entry| (entry.note.clone(), entry.folded.clone())).unzip();
        Self { failed, notes, cache }
    }

    pub(crate) fn len(&self) -> usize {
        self.notes.len()
    }

    pub(crate) fn recent(&self, window: &Window, include_empty: bool, offset: usize, limit: usize) -> Page<Arc<Note>> {
        recent(&self.notes, window, include_empty, offset, limit)
    }

    pub(crate) fn read(&self, reference: Option<&str>, until: DateTime<Local>) -> Option<&Note> {
        let start = self.notes.partition_point(|n| n.date >= until);
        let prior = &self.notes[start..];
        match reference {
            Some(id) => resolve(prior, id).ok().map(Arc::as_ref),
            None => prior.first().map(Arc::as_ref),
        }
    }

    /// None when a part of the notes could not be searched: fewer hits would
    /// read as "there is no such note".
    pub(crate) fn search(&self, query: &str, window: &Window, offset: usize, limit: usize) -> Option<Page<Hit>> {
        let (page, complete) = search_impl(&self.notes, query, window, offset, limit, Some(&self.cache));
        complete.then_some(page)
    }
}

// Swift NoteRecall scores non-overlapping substrings, stemming only the query.
// Keep secondary OCR/live text searchable within the same per-term body cap.
fn score(note: &Note, stems: &[String], cache: Option<&std::sync::OnceLock<FoldedText>>) -> Option<usize> {
    let temporary;
    let FoldedText { title, summary, body, ocr, live } = match cache {
        Some(cell) => cell.get_or_init(|| FoldedText::new(note)),
        None => {
            temporary = FoldedText::new(note);
            &temporary
        }
    };
    let mut score = 0;
    for term in stems {
        let hits = [Some(body.as_str()), ocr.as_deref(), live.as_deref()]
            .into_iter().flatten().flat_map(|text| text.matches(term.as_str())).take(10).count();
        let points = 5 * title.matches(term.as_str()).count() + 3 * summary.matches(term.as_str()).count() + hits;
        if points == 0 && !note.id.get(..term.len()).is_some_and(|id| id.eq_ignore_ascii_case(term)) {
            return None;
        }
        score += points;
    }
    Some(score)
}

/// Best matches first; equal scores newest first.
pub fn search(notes: &[Arc<Note>], query: &str, window: &Window, offset: usize, limit: usize) -> Page<Hit> {
    search_impl(notes, query, window, offset, limit, None).0
}

/// The page, and whether every note was searched.
fn search_impl(
    notes: &[Arc<Note>], query: &str, window: &Window, offset: usize, limit: usize,
    cache: Option<&[Arc<std::sync::OnceLock<FoldedText>>]>,
) -> (Page<Hit>, bool) {
    let stems = query_stems(query);
    if stems.is_empty() {
        return (Page { items: Vec::new(), total: 0 }, true);
    }
    // A linear scan over every note's text, split across the cores.
    let workers = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4).min(8);
    let chunk = notes.len().div_ceil(workers).max(1);
    let stems_ref = &stems;
    let mut complete = true;
    let mut matches: Vec<(usize, &Arc<Note>)> = std::thread::scope(|scope| {
        let handles: Vec<_> = notes
            .chunks(chunk)
            .enumerate()
            .map(|(block, part)| {
                scope.spawn(move || {
                    part.iter().enumerate()
                        .filter(|(_, note)| window.contains(note))
                        .filter_map(|(i, note)| {
                            let cell = cache.map(|cells| cells[block * chunk + i].as_ref());
                            score(note, stems_ref, cell).map(|score| (score, note))
                        })
                        .collect::<Vec<_>>()
                })
            })
            .collect();
        let mut found = Vec::new();
        for handle in handles {
            match handle.join() {
                Ok(part) => found.extend(part),
                Err(_) => complete = false,
            }
        }
        found
    });
    matches.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| b.1.date.cmp(&a.1.date)).then_with(|| a.1.id.cmp(&b.1.id)));
    let total = matches.len();
    let items = matches
        .into_iter()
        .skip(offset)
        .take(limit)
        .map(|(_, note)| Hit { snippet: snippet(note, &stems), note: note.clone() })
        .collect();
    (Page { items, total }, complete)
}

/// The text around the first matching word, on one line.
fn snippet(note: &Note, stems: &[String]) -> String {
    const RADIUS: usize = 120;
    let sources = [
        Some(note.text.as_str()),
        note.ocr_text.as_deref(),
        note.live_text.as_deref(),
        note.summary.as_deref(),
    ];
    for source in sources.into_iter().flatten() {
        let flat: Vec<char> = compose(source).chars().map(|c| if c == '\n' { ' ' } else { c }).collect();
        if let Some(offset) = first_match(&flat, stems) {
            let start = offset.saturating_sub(RADIUS);
            let end = (offset + RADIUS).min(flat.len());
            let mut out = String::new();
            if start > 0 {
                out.push('…');
            }
            out.extend(&flat[start..end]);
            if end < flat.len() {
                out.push('…');
            }
            return out;
        }
    }
    preview(note)
}

/// Character offset of the first matching word.
fn first_match(chars: &[char], stems: &[String]) -> Option<usize> {
    let mut start = None;
    for index in 0..=chars.len() {
        let in_word = index < chars.len() && chars[index].is_alphanumeric();
        match (start, in_word) {
            (None, true) => start = Some(index),
            (Some(begin), false) => {
                let word = folded(&chars[begin..index].iter().collect::<String>());
                if stems.iter().any(|term| word.contains(term.as_str())) {
                    return Some(begin);
                }
                start = None;
            }
            _ => {}
        }
    }
    None
}

// MARK: - Listings

pub fn recent(
    notes: &[Arc<Note>],
    window: &Window,
    include_empty: bool,
    offset: usize,
    limit: usize,
) -> Page<Arc<Note>> {
    let matching: Vec<&Arc<Note>> = notes
        .iter()
        .filter(|note| window.contains(note) && (include_empty || !note.is_empty()))
        .collect();
    let total = matching.len();
    Page { items: matching.into_iter().skip(offset).take(limit).cloned().collect(), total }
}

/// A note by its id, an unambiguous prefix of the id, or its file name (with or
/// without extension, or the name of its `.meta.json`).
pub fn resolve<'a>(notes: &'a [Arc<Note>], reference: &str) -> Result<&'a Arc<Note>, String> {
    let reference = reference.trim();
    if reference.is_empty() {
        return Err("id is required".to_string());
    }
    let name = reference.rsplit(['/', '\\']).next().unwrap_or(reference);
    let base = name
        .strip_suffix(".meta.json")
        .or_else(|| name.strip_suffix(".metadata.json"))
        .unwrap_or(name);
    let upper = reference.to_uppercase();

    if let Some(note) = notes.iter().find(|note| note.id == upper) {
        return Ok(note);
    }
    if let Some(note) = notes.iter().find(|note| {
        note.file_name == name || note.path.file_name().and_then(|n| n.to_str()) == Some(name)
    }) {
        return Ok(note);
    }
    let by_base: Vec<&Arc<Note>> = notes
        .iter()
        .filter(|note| note.file_name.rsplit_once('.').map(|(stem, _)| stem) == Some(base))
        .collect();
    match by_base.len() {
        1 => return Ok(by_base[0]),
        0 => {}
        _ => return Err(ambiguous(reference, &by_base)),
    }
    let by_prefix: Vec<&Arc<Note>> = notes.iter().filter(|note| note.id.starts_with(&upper)).collect();
    match by_prefix.len() {
        1 => Ok(by_prefix[0]),
        0 => Err(format!("No note matches \"{reference}\".")),
        _ => Err(ambiguous(reference, &by_prefix)),
    }
}

fn ambiguous(reference: &str, notes: &[&Arc<Note>]) -> String {
    let shown: Vec<String> =
        notes.iter().take(5).map(|note| format!("{} ({})", note.id, note.file_name)).collect();
    format!("\"{reference}\" matches {} notes: {}", notes.len(), shown.join(", "))
}

// MARK: - Rendering

pub fn format_date(date: DateTime<Local>, seconds: bool) -> String {
    date.format(if seconds { "%Y-%m-%d %H:%M:%S" } else { "%Y-%m-%d %H:%M" }).to_string()
}

fn format_seconds(value: f64) -> String {
    if value < 1.0 {
        format!("{value:.3} s")
    } else if value < 60.0 {
        format!("{value:.1} s")
    } else {
        format!("{value:.0} s ({:.0} min)", value / 60.0)
    }
}

/// `duration: 4101 s (68 min) · speech: speech · chars: 312 · device: iPhone · updated: …`
pub fn facts(note: &Note) -> String {
    let mut parts = Vec::new();
    if let Some(duration) = note.duration {
        parts.push(format!("duration: {}", format_seconds(duration)));
    }
    if let Some(speech) = &note.speech {
        parts.push(format!("speech: {speech}"));
    }
    parts.push(format!("chars: {}", note.chars()));
    if let Some(device) = &note.device {
        parts.push(format!("device: {device}"));
    }
    parts.push(format!("updated: {}", format_date(note.updated, true)));
    parts.join(" · ")
}

/// The summary, else the first 240 characters of the text on one line.
pub fn preview(note: &Note) -> String {
    if let Some(summary) = &note.summary {
        return summary.clone();
    }
    let source = if note.text.is_empty() { note.ocr_text.as_deref().unwrap_or("") } else { &note.text };
    let flat: String = source.chars().map(|c| if c == '\n' { ' ' } else { c }).collect();
    if flat.chars().count() > 240 {
        flat.chars().take(240).collect::<String>() + "…"
    } else {
        flat
    }
}

/// One listing entry: header, facts, then `detail` (a snippet or preview).
pub fn line(note: &Note, detail: &str) -> String {
    let mut out = format!("[{}] {} · {}", note.id, format_date(note.date, false), note.kind.as_str());
    if let Some(title) = &note.title {
        out.push_str(" · ");
        out.push_str(title);
    }
    out.push_str("\n  ");
    out.push_str(&facts(note));
    if !detail.is_empty() {
        out.push_str("\n  ");
        out.push_str(detail);
    }
    out
}

/// ` (1–10 of 42)` for a page that is not the whole result.
pub fn range(offset: usize, count: usize, total: usize) -> String {
    if offset == 0 && count == total {
        String::new()
    } else {
        format!(" ({}–{} of {total})", offset + 1, offset + count)
    }
}

/// A page of search hits as text: what the CLI prints and the MCP server
/// returns. `offset` is the one the page was asked with.
pub fn render_search(page: &Page<Hit>, query: &str, offset: usize) -> String {
    if page.total == 0 {
        return format!("No notes match \"{query}\".");
    }
    if page.items.is_empty() {
        return format!("No more matches: {} in all.", page.total);
    }
    let entries: Vec<String> = page.items.iter().map(|hit| line(&hit.note, &hit.snippet)).collect();
    format!(
        "{} note(s) match \"{query}\"{}:\n\n{}",
        page.total,
        range(offset, entries.len(), page.total),
        entries.join("\n\n")
    )
}

/// A page of a listing as text, each note with its preview.
pub fn render_recent(page: &Page<Arc<Note>>, offset: usize) -> String {
    if page.total == 0 {
        return "No notes in that window.".to_string();
    }
    if page.items.is_empty() {
        return format!("No more notes: {} in that window.", page.total);
    }
    let entries: Vec<String> = page.items.iter().map(|note| line(note, &preview(note))).collect();
    format!(
        "{} note(s) in that window{}:\n\n{}",
        page.total,
        range(offset, entries.len(), page.total),
        entries.join("\n\n")
    )
}

/// A note in full: provenance, then every text variant under its own label.
/// Without `full` each variant is cut at `MAX_NOTE_CHARS` and says so.
pub fn render_note(note: &Note, full: bool) -> String {
    let mut out = format!("id: {}\nfile: {}\n", note.id, note.path.display());
    out.push_str(&format!("date: {}\n", format_date(note.date, true)));
    out.push_str(&format!("kind: {}\n", note.kind.as_str()));
    if let Some(title) = &note.title {
        out.push_str(&format!("title: {title}\n"));
    }
    out.push_str(&facts(note));
    out.push('\n');
    if let Some(input) = &note.audio_input {
        out.push_str(&format!("audio input: {input}\n"));
    }
    if let Some((latitude, longitude)) = note.location {
        out.push_str(&format!("location: {latitude:.5}, {longitude:.5}\n"));
    }
    if let Some(summary) = &note.summary {
        out.push_str(&format!("summary (model-written): {summary}\n"));
    }

    let body_label = match note.kind {
        NoteKind::Text => "text",
        NoteKind::Audio => "transcript",
        _ => "document text",
    };
    let variants = [
        (body_label, Some(note.text.as_str()).filter(|text| !text.is_empty())),
        ("live text (heard while recording)", note.live_text.as_deref()),
        ("ocr text", note.ocr_text.as_deref()),
    ];
    let mut any = false;
    for (label, text) in variants {
        let Some(text) = text else { continue };
        any = true;
        let total = text.chars().count();
        out.push_str(&format!("\n## {label}\n"));
        if !full && total > MAX_NOTE_CHARS {
            out.extend(text.chars().take(MAX_NOTE_CHARS));
            out.push_str(&format!(
                "\n[truncated: {MAX_NOTE_CHARS} of {total} characters shown; read with full: true for all of it]\n"
            ));
        } else {
            out.push_str(text);
            out.push('\n');
        }
    }
    if !any {
        out.push_str(match (note.kind, note.speech.as_deref()) {
            (kind, speech) if awaits_transcript(kind, speech) => "\n(no transcript yet)\n",
            (NoteKind::Audio, _) => "\n(no speech text)\n",
            _ => "\n(no text)\n",
        });
    }
    out
}

// MARK: - Dates

/// `YYYY-MM-DD`, `YYYY-MM-DDTHH:MM[:SS]` in local time, or ISO 8601 with a zone.
pub fn parse_date(raw: &str) -> Result<DateTime<Local>, String> {
    let raw = raw.trim();
    let local = |naive: NaiveDateTime| Local.from_local_datetime(&naive).earliest();
    if let Ok(date) = DateTime::parse_from_rfc3339(raw) {
        return Ok(date.with_timezone(&Local));
    }
    for format in ["%Y-%m-%dT%H:%M:%S", "%Y-%m-%dT%H:%M", "%Y-%m-%d %H:%M:%S", "%Y-%m-%d %H:%M"] {
        if let Some(date) = NaiveDateTime::parse_from_str(raw, format).ok().and_then(local) {
            return Ok(date);
        }
    }
    if let Some(date) = NaiveDate::parse_from_str(raw, "%Y-%m-%d")
        .ok()
        .and_then(|day| day.and_hms_opt(0, 0, 0))
        .and_then(local)
    {
        return Ok(date);
    }
    Err(format!(
        "\"{raw}\" is not a date (YYYY-MM-DD, YYYY-MM-DDTHH:MM[:SS] in local time, or ISO 8601 with a zone)"
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    /// Both spellings of `й`, `ё` and `ü` find each other, and the preview starts at the word.
    #[test]
    fn two_character_letters_are_found() {
        let filler = "слово ".repeat(60);
        let notes = [
            note("AAAAAAAA", 1, None, &format!("{filler}синии\u{306} чаи\u{306}ник, Mu\u{308}nchen")),
            note("BBBBBBBB", 2, None, &format!("{filler}синий чайник, München")),
        ];
        for query in ["чайник", "чаи\u{306}ник", "München", "mu\u{308}nchen"] {
            let page = search(&notes, query, &Window::default(), 0, 10);
            assert_eq!(page.total, 2, "{query}");
            assert!(page.items.iter().all(|hit| hit.snippet.contains("чайник")), "{query}");
        }
    }

    fn note(id: &str, day: u32, title: Option<&str>, text: &str) -> Arc<Note> {
        let date = Local.with_ymd_and_hms(2026, 11, day, 10, 0, 0).unwrap();
        Arc::new(Note {
            id: id.to_string(),
            path: PathBuf::from(format!("/lib/Recordings/Wimm_2026-11-{day:02}_10-00-00_{id}.txt")),
            file_name: format!("Wimm_2026-11-{day:02}_10-00-00_{id}.txt"),
            kind: NoteKind::Text,
            date,
            updated: date,
            title: title.map(str::to_string),
            summary: None,
            text: text.to_string(),
            live_text: None,
            ocr_text: None,
            duration: None,
            speech: None,
            device: None,
            audio_input: None,
            recording_id: None,
            location: None,
        })
    }

    fn sample() -> Vec<Arc<Note>> {
        vec![
            note("CCCC0003", 3, None, "Оформил подписку на журнал. Подписка стоит дорого."),
            note("BBBB0002", 2, Some("Подписки"), "Список сервисов и tools"),
            note("AAAA0001", 1, None, "Ёлка и еловые ветки. Nothing about the other topic."),
        ]
    }

    #[test]
    fn stems_ignore_word_endings() {
        assert_eq!(stem("подписка"), stem("подписку"));
        assert_eq!(stem("подписка"), stem("подписки"));
        assert_eq!(stem("tools"), "tool");
        assert_eq!(stem("class"), "class");
        assert_eq!(stem("кот"), "кот");
    }

    /// Swift starts at the first word of the query, a reviewed difference in ADR 001.
    #[test]
    fn a_preview_starts_at_the_first_match_in_the_text() {
        let notes = vec![note("AAAA0001", 1, None, &format!("Маяк {}берег", "река ".repeat(60)))];
        let page = search(&notes, "берег маяк", &Window::default(), 0, 10);
        assert!(page.items[0].snippet.starts_with("Маяк"), "{}", page.items[0].snippet);
    }

    #[test]
    fn search_requires_every_word_and_ranks_titles_first() {
        let notes = sample();
        let page = search(&notes, "подписка", &Window::default(), 0, 10);
        assert_eq!(page.total, 2);
        assert_eq!(page.items[0].note.id, "BBBB0002", "a title match outranks body matches");
        assert!(page.items[1].snippet.contains("подписку"));

        assert_eq!(search(&notes, "подписка журнал", &Window::default(), 0, 10).total, 1);
        assert_eq!(search(&notes, "подписка самолёт", &Window::default(), 0, 10).total, 0);
        assert_eq!(search(&notes, "елка", &Window::default(), 0, 10).total, 1, "ё reads as е");
        assert_eq!(search(&notes, "TOOL", &Window::default(), 0, 10).total, 1);
        assert_eq!(search(&notes, "  ", &Window::default(), 0, 10).total, 0);
    }

    #[test]
    fn ranking_is_stable_across_pages_and_input_orders() {
        let a = note("AAAA0001", 1, None, "берег");
        let b = note("BBBB0002", 1, None, "берег");
        for notes in [[a.clone(), b.clone()], [b, a]] {
            let page = |offset| search(&notes, "берег", &Window::default(), offset, 1);
            assert_eq!(page(0).items[0].note.id, "AAAA0001");
            assert_eq!(page(1).items[0].note.id, "BBBB0002");
        }
    }

    #[test]
    fn secondary_text_shares_body_cap() {
        let mut n = note("AAAA0001", 1, None, "берег");
        let data = Arc::make_mut(&mut n);
        data.live_text = Some("камень ".repeat(12));
        data.ocr_text = Some("песок".into());
        assert_eq!(score(&n, &query_stems("берег камень песок"), None), Some(12));
    }

    #[test]
    fn search_pages_and_windows() {
        let notes = sample();
        let page = search(&notes, "подписка", &Window::default(), 1, 10);
        assert_eq!((page.total, page.items.len()), (2, 1));
        let window = Window { since: Some(parse_date("2026-11-03").unwrap()), ..Default::default() };
        assert_eq!(search(&notes, "подписка", &window, 0, 10).total, 1);
    }

    #[test]
    fn pages_render_the_same_for_every_caller() {
        let notes = sample();
        let all = Window::default();

        let first = render_search(&search(&notes, "подписка", &all, 0, 1), "подписка", 0);
        assert!(first.starts_with("2 note(s) match \"подписка\" (1–1 of 2):\n\n[BBBB0002] "), "{first}");
        let whole = render_search(&search(&notes, "подписка", &all, 0, 10), "подписка", 0);
        assert!(whole.starts_with("2 note(s) match \"подписка\":\n\n") && whole.contains("\n\n[CCCC0003] "), "{whole}");
        assert_eq!(render_search(&search(&notes, "подписка", &all, 5, 10), "подписка", 5), "No more matches: 2 in all.");
        assert_eq!(render_search(&search(&notes, "самолёт", &all, 0, 10), "самолёт", 0), "No notes match \"самолёт\".");

        let listed = render_recent(&recent(&notes, &all, true, 1, 1), 1);
        assert!(listed.starts_with("3 note(s) in that window (2–2 of 3):\n\n[BBBB0002] "), "{listed}");
        assert_eq!(render_recent(&recent(&notes, &all, true, 3, 10), 3), "No more notes: 3 in that window.");
        let none = Window { since: Some(parse_date("2027-01-01").unwrap()), ..Default::default() };
        assert_eq!(render_recent(&recent(&notes, &none, true, 0, 10), 0), "No notes in that window.");
    }

    #[test]
    fn recent_respects_the_window() {
        let notes = sample();
        let window = Window {
            since: Some(parse_date("2026-11-02").unwrap()),
            until: Some(parse_date("2026-11-03").unwrap()),
            ..Default::default()
        };
        let page = recent(&notes, &window, true, 0, 10);
        assert_eq!(page.total, 1);
        assert_eq!(page.items[0].id, "BBBB0002");
    }

    #[test]
    fn resolve_by_id_prefix_and_names() {
        let notes = sample();
        assert_eq!(resolve(&notes, "bbbb0002").unwrap().id, "BBBB0002");
        assert_eq!(resolve(&notes, "AAAA").unwrap().id, "AAAA0001");
        assert_eq!(resolve(&notes, "Wimm_2026-11-03_10-00-00_CCCC0003.txt").unwrap().id, "CCCC0003");
        assert_eq!(resolve(&notes, "Wimm_2026-11-03_10-00-00_CCCC0003").unwrap().id, "CCCC0003");
        assert_eq!(resolve(&notes, "Wimm_2026-11-03_10-00-00_CCCC0003.meta.json").unwrap().id, "CCCC0003");
        assert!(resolve(&notes, "ZZZZ").unwrap_err().contains("No note"));
        let mut two = sample();
        two.push(note("AAAA0009", 4, None, "x"));
        assert!(resolve(&two, "AAAA").unwrap_err().contains("matches 2 notes"));
    }

    #[test]
    fn render_note_tells_an_unfinished_transcript_from_silence() {
        let audio = |speech: Option<&str>| {
            let mut note = (*note("a", 1, None, "")).clone();
            note.kind = NoteKind::Audio;
            note.speech = speech.map(str::to_string);
            render_note(&note, true)
        };
        assert!(audio(None).ends_with("(no transcript yet)\n"));
        assert!(audio(Some("failed")).ends_with("(no transcript yet)\n"));
        assert!(audio(Some("no_speech")).ends_with("(no speech text)\n"));
        assert!(audio(Some("skipped:silence")).ends_with("(no speech text)\n"));
    }

    #[test]
    fn render_note_truncates_only_without_full() {
        let long = "я".repeat(MAX_NOTE_CHARS + 10);
        let big = note("DDDD0004", 4, Some("Длинная"), &long);
        let short = render_note(&big, false);
        assert!(short.contains("[truncated: 20000 of 20010 characters shown"));
        let full = render_note(&big, true);
        assert!(!full.contains("[truncated") && full.contains(&long));
    }

    #[test]
    fn parses_the_documented_date_forms() {
        assert_eq!(format_date(parse_date("2026-11-29").unwrap(), true), "2026-11-29 00:00:00");
        assert_eq!(format_date(parse_date("2026-11-29T08:05").unwrap(), true), "2026-11-29 08:05:00");
        assert_eq!(format_date(parse_date("2026-11-29T08:05:09").unwrap(), true), "2026-11-29 08:05:09");
        assert!(parse_date("2026-11-29T00:19:25Z").is_ok());
        assert!(parse_date("yesterday").is_err());
    }
}
