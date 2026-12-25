//! What the model calls of a period cost, by the event log alone: every metered call leaves a `response` there with
//! its counters, the kind of work and, for a transcription, the seconds of sound. No provider is asked and no note is
//! read. Whatever is not known is said, and never counts as free.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::PathBuf;
use std::{fs, io};

use chrono::{DateTime, Datelike, Days, LocalResult, NaiveDate, NaiveDateTime, NaiveTime, TimeDelta, TimeZone, Utc};
use serde::de::IgnoredAny;
use serde::Deserialize;
use unicode_segmentation::UnicodeSegmentation;

use crate::prices::{self, Table, Usage};
use crate::Store;

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Asked {
    /// So many days back, at least one, unless `since` is given.
    days: i64,
    /// Days as the user wrote them. The last one is counted whole.
    since: Option<String>,
    until: Option<String>,
    /// `model`, `day`, `provider` or `note`; anything else is by operation.
    group_by: String,
    /// The dearest rows only; 0 for all.
    limit: usize,
    /// Add the models of the log to the price table instead.
    #[serde(default)]
    init_prices: bool,
}

/// A line of the log, without its texts.
#[derive(Deserialize)]
struct Line {
    timestamp: String,
    kind: String,
    phase: Option<String>,
    model: Option<String>,
    provider: Option<String>,
    attributes: Option<HashMap<String, String>>,
    error: Option<IgnoredAny>,
}

struct Call {
    day: NaiveDate,
    model: String,
    provider: String,
    operation: String,
    note: Option<String>,
    /// `None` only for a call on the device.
    usage: Option<Usage>,
    seconds: f64,
    is_local: bool,
}

#[derive(Default)]
struct Found {
    calls: Vec<Call>,
    /// Calls of the period without counters, from before they were logged.
    unmetered: usize,
    /// Lines of the whole log that nobody can read, whatever their day was.
    broken: usize,
}

pub(crate) fn log_folder(store: &Store) -> PathBuf {
    store.base_dir().join("logs/events")
}

/// The files of the event log, by name. No folder is an empty log, one that cannot be listed is not.
pub(crate) fn log_files(store: &Store) -> Result<Vec<PathBuf>, String> {
    let folder = log_folder(store);
    let failed = |error: io::Error| format!("The event log {} cannot be listed: {error}", folder.display());
    let entries = match fs::read_dir(&folder) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        entries => entries.map_err(failed)?,
    };
    let mut files = entries.map(|entry| Ok(entry?.path())).collect::<io::Result<Vec<_>>>().map_err(failed)?;
    files.sort();
    Ok(files)
}

// MARK: - Period

/// The moment a clock shows this time: the first one where it shows it twice, the next one where it never does.
pub(crate) fn first_moment<Tz: TimeZone>(time: NaiveDateTime, zone: &Tz) -> DateTime<Utc> {
    let found = (0..=48).find_map(|half_hours| {
        let time = time + TimeDelta::minutes(30 * half_hours);
        let (one, other) = match zone.from_local_datetime(&time) {
            LocalResult::Single(date) => return Some(date.to_utc()),
            LocalResult::Ambiguous(one, other) => (one.to_utc(), other.to_utc()),
            LocalResult::None => return None,
        };
        // chrono counts the moment of the change itself among those that are shown twice.
        let is_shown = |date: &DateTime<Utc>| date.with_timezone(zone).naive_local() == time;
        Some(one.min(other)).filter(is_shown).or(Some(one.max(other)))
    });
    found.unwrap_or_else(|| time.and_utc())
}

/// From the first moment up to, and without, the second. Days are the calendar's, 23 or 25 hours long where the clock changes.
fn period<Tz: TimeZone>(asked: &Asked, now: &DateTime<Tz>) -> Result<(DateTime<Utc>, DateTime<Utc>), String> {
    let zone = now.timezone();
    let day = |text: &str, name: &str| {
        // At the ends of its calendar chrono panics when it is asked for the moment in another zone.
        let day = NaiveDate::parse_from_str(text.trim(), "%Y-%m-%d").ok().filter(|day| (1..=9999).contains(&day.year()));
        day.ok_or_else(|| format!("--{name} must be YYYY-MM-DD"))
    };
    let (end, clock) = match &asked.until {
        Some(until) => {
            let next = day(until, "until")?.succ_opt().ok_or("--until must be YYYY-MM-DD")?.and_time(NaiveTime::MIN);
            (first_moment(next, &zone), next)
        }
        // The log holds whole seconds, and the one that is running counts.
        None => (now.to_utc() + TimeDelta::seconds(1), now.naive_local()),
    };
    let start = match &asked.since {
        Some(since) => first_moment(day(since, "since")?.and_time(NaiveTime::MIN), &zone),
        None => {
            let start = clock.checked_sub_days(Days::new(asked.days.max(1).unsigned_abs())).filter(|start| start.year() > 0);
            start.map_or(DateTime::<Utc>::MIN_UTC, |start| first_moment(start, &zone))
        }
    };
    Ok((start, end))
}

// MARK: - Reading

fn moment(text: &str) -> Option<DateTime<Utc>> {
    let date = DateTime::parse_from_rfc3339(text).or_else(|_| DateTime::parse_from_str(text, "%Y-%m-%dT%H:%M:%S%z"));
    DateTime::from_timestamp(date.ok()?.timestamp(), 0)
}

fn read<Tz: TimeZone>(store: &Store, asked: &Asked, now: &DateTime<Tz>) -> Result<Found, String> {
    let (start, end) = period(asked, now)?;
    let zone = now.timezone();
    let mut found = Found::default();
    for file in log_files(store)?.into_iter().filter(|file| file.extension().is_some_and(|ending| ending == "jsonl")) {
        let bytes = fs::read(&file).map_err(|error| format!("The event log {} cannot be read: {error}", file.display()))?;
        for line in bytes.split(|byte| *byte == b'\n').filter(|line| !line.trim_ascii().is_empty()) {
            let line = serde_json::from_slice::<Line>(line).ok().and_then(|line| Some((moment(&line.timestamp)?, line)));
            let Some((date, line)) = line else {
                found.broken += 1;
                continue;
            };
            if line.kind != "llm" || line.phase.as_deref() != Some("response") || line.error.is_some() || date < start || date >= end {
                continue;
            }
            let Some(mut attributes) = line.attributes else { continue };
            let usage = Usage::of_attributes(&attributes);
            let is_local = attributes.get("engine").is_some_and(|engine| engine == "on-device");
            if usage.is_none() && !is_local {
                found.unmetered += 1;
                continue;
            }
            found.calls.push(Call {
                day: date.with_timezone(&zone).date_naive(),
                model: line.model.unwrap_or_else(|| "unknown".into()),
                provider: line.provider.unwrap_or_else(|| "unknown".into()),
                operation: attributes.remove("operation").unwrap_or_else(|| "other".into()),
                note: attributes.remove("note_file"),
                usage,
                seconds: attributes.get("audio_sec").and_then(|text| text.parse().ok()).filter(|seconds: &f64| seconds.is_finite()).unwrap_or(0.0),
                is_local,
            });
        }
    }
    Ok(found)
}

// MARK: - Report

#[derive(Default)]
struct Sum {
    input: i64,
    output: i64,
    audio: i64,
    reasoning: i64,
    /// The part of `reasoning` that only an older record's total tells.
    estimated: i64,
    usd: f64,
    /// Calls whose model has no price.
    unpriced: usize,
}

fn sum<'a>(calls: impl IntoIterator<Item = &'a Call>, table: Option<&Table>) -> Sum {
    let mut sum = Sum::default();
    for call in calls {
        // On the device: free, and the only call without counters here.
        let Some(usage) = &call.usage else { continue };
        for (to, count) in [(&mut sum.input, usage.input), (&mut sum.output, usage.output), (&mut sum.audio, usage.audio)] {
            *to = to.saturating_add(count.unwrap_or(0));
        }
        let (reasoning, is_estimated) = usage.reasoning();
        sum.reasoning = sum.reasoning.saturating_add(reasoning);
        if is_estimated {
            sum.estimated = sum.estimated.saturating_add(reasoning);
        }
        match table.map(|table| table.cost(usage, &call.model)) {
            Some(Some(cost)) => sum.usd += cost.total(),
            Some(None) => sum.unpriced += 1,
            None => {}
        }
    }
    sum
}

/// The report in words, or what stands in its way.
pub(crate) fn report<Tz: TimeZone>(store: &Store, asked: &Asked, now: &DateTime<Tz>) -> Result<String, String> {
    let Found { calls, unmetered, broken } = read(store, asked, now)?;
    let mut lines = if calls.is_empty() { nothing(store, unmetered) } else if asked.init_prices { init_prices(store, &calls, now)? } else {
        let table = Table::read(store);
        let priced = table.as_ref().ok().and_then(Option::as_ref);
        let mut lines = summary(&calls, &table);
        lines.extend(groups(asked, &calls, priced));
        lines.extend(status(store, &calls, &table));
        lines
    };
    if broken > 0 {
        lines.push(format!("⚠️  {broken} line(s) of the event log cannot be read and are not counted."));
    }
    Ok(lines.join("\n"))
}

fn nothing(store: &Store, unmetered: usize) -> Vec<String> {
    let mut lines = vec![format!("No metered LLM calls found in {}", log_folder(store).display())];
    if unmetered > 0 {
        // From before the counters were logged. Without a word it would look like an empty period.
        lines.push(format!("{unmetered} LLM call(s) are logged for this period but carry no token counters —"));
        lines.push("they predate cost metering. Calls made from now on will be counted.".into());
    } else {
        lines.push("Nothing has been logged for the selected period yet.".into());
    }
    lines
}

fn init_prices<Tz: TimeZone>(store: &Store, calls: &[Call], now: &DateTime<Tz>) -> Result<Vec<String>, String> {
    let models: BTreeSet<&str> = calls.iter().map(|call| call.model.as_str()).filter(|model| !["", "unknown"].contains(model)).collect();
    let count = prices::add_rows(store, models, now.to_utc().date_naive())?;
    Ok(vec![
        format!("Wrote price skeleton with {count} models to:"),
        format!("  {}", prices::file(store).display()),
        "Fill in USD per 1M tokens from the provider's pricing page, then re-run `wimm-cli cost`.".into(),
    ])
}

fn summary(calls: &[Call], table: &Result<Option<Table>, String>) -> Vec<String> {
    let total = sum(calls, table.as_ref().ok().and_then(Option::as_ref));
    let notes = calls.iter().filter_map(|call| call.note.as_deref()).collect::<BTreeSet<_>>().len();
    // Apart from each other: free minutes among the paid ones would make a paid one look cheaper than it is.
    let minutes = |is_local: bool| calls.iter().filter(|call| call.is_local == is_local).map(|call| call.seconds).sum::<f64>() / 60.0;
    let (paid, free) = (minutes(false), minutes(true));
    let mut lines = vec![
        "💸 WIMM cost report".to_string(),
        format!("   Calls:          {}", calls.len()),
        format!("   Notes touched:  {notes}"),
        format!("   Tokens in/out:  {} / {}", grouped(total.input), grouped(total.output)),
    ];
    if total.reasoning > 0 {
        let mut line = format!("   Thinking:       {} (billed as output)", grouped(total.reasoning));
        if total.estimated > 0 {
            line += &format!(" — {} estimated as total − in − out on older records", grouped(total.estimated));
        }
        lines.push(line);
    }
    if total.audio > 0 {
        lines.push(format!("   Audio tokens:   {}", grouped(total.audio)));
    }
    if paid > 0.0 {
        lines.push(format!("   Audio to cloud: {paid:.1} min"));
    }
    if free > 0.0 {
        lines.push(format!("   On-device:      {free:.1} min (free)"));
    }
    match table {
        Ok(Some(_)) => {
            let left_out = if total.unpriced == 0 { String::new() } else { format!("  ({} call(s) had no price and are excluded)", total.unpriced) };
            lines.push(format!("   Cost:           {}{left_out}", money(total.usd)));
            if paid > 1.0 {
                lines.push(format!("   Per minute:     {} / min sent to the cloud", money(total.usd / paid)));
            }
            if notes > 0 {
                lines.push(format!("   Per note:       {}", money(total.usd / notes as f64)));
            }
        }
        Ok(None) => lines.push("   Cost:           unknown — no price table (run `wimm-cli cost --init-prices`)".into()),
        Err(_) => lines.push("   Cost:           unknown — the price table cannot be read".into()),
    }
    lines.push(String::new());
    lines
}

fn groups(asked: &Asked, calls: &[Call], table: Option<&Table>) -> Vec<String> {
    let mut groups: BTreeMap<String, Vec<&Call>> = BTreeMap::new();
    for call in calls {
        let name = match asked.group_by.as_str() {
            "model" => call.model.clone(),
            "day" => call.day.to_string(),
            "provider" => call.provider.clone(),
            "note" => call.note.clone().unwrap_or_else(|| "(unattributed)".into()),
            _ => call.operation.clone(),
        };
        groups.entry(name).or_default().push(call);
    }
    let mut rows: Vec<(String, usize, Sum)> =
        groups.into_iter().map(|(name, calls)| (name, calls.len(), sum(calls, table))).collect();
    rows.sort_by(|a, b| b.2.usd.total_cmp(&a.2.usd).then(b.1.cmp(&a.1)));
    if asked.limit > 0 {
        rows.truncate(asked.limit);
    }
    let row = |cells: [&str; 5], cost: &str| {
        let cells: Vec<String> = cells.iter().zip([28, 7, 12, 10, 12]).map(|(cell, width)| padded(cell, width)).collect();
        format!("  {} {cost}", cells.join(" "))
    };
    let mut lines = vec![format!("By {}:", asked.group_by), row(["name", "calls", "tok in", "tok out", "thinking"], "cost")];
    for (name, count, sum) in &rows {
        let reasoning = match (sum.reasoning, sum.estimated) {
            (0, _) => "—".into(),
            (count, estimated) => format!("{}{}", if estimated > 0 { "~" } else { "" }, grouped(count)),
        };
        let cost = table.map_or_else(|| "—".into(), |_| money(sum.usd));
        lines.push(row([name, &count.to_string(), &grouped(sum.input), &grouped(sum.output), &reasoning], &cost));
    }
    if rows.iter().any(|(_, _, sum)| sum.estimated > 0) {
        lines.push("  ~ thinking partly estimated as total − in − out (records before tokens_thoughts)".into());
    }
    lines.push(String::new());
    lines
}

fn status(store: &Store, calls: &[Call], table: &Result<Option<Table>, String>) -> Vec<String> {
    let path = prices::file(store);
    let table = match table {
        Ok(Some(table)) => table,
        Ok(None) => return vec![
            format!("No price table at {}.", path.display()),
            "Run `wimm-cli cost --init-prices` to write a skeleton, then fill in the rates.".into(),
        ],
        Err(reason) => return vec![reason.clone(), "Correct it by hand: `--init-prices` does not replace it.".into()],
    };
    let mut lines = vec![format!("Price table: version {}, {} models — {}", table.version, table.len(), path.display())];
    let missing: BTreeSet<&str> = calls.iter().map(|call| call.model.as_str()).filter(|model| *model != "unknown" && !table.has(model)).collect();
    if !missing.is_empty() {
        lines.push(format!("⚠️  No price for: {}", missing.into_iter().collect::<Vec<_>>().join(", ")));
        lines.push("   Those calls are excluded from the totals above, not counted as free.".into());
    }
    lines
}

fn money(usd: f64) -> String {
    if usd > 0.0 && usd < 0.01 { format!("${usd:.4}") } else { format!("${usd:.2}") }
}

/// `1 234 567`
pub(crate) fn grouped(count: i64) -> String {
    let digits = count.unsigned_abs().to_string();
    let mut text = String::from(if count < 0 { "-" } else { "" });
    for (index, digit) in digits.chars().enumerate() {
        if index > 0 && (digits.len() - index).is_multiple_of(3) {
            text.push(' ');
        }
        text.push(digit);
    }
    text
}

/// Cut or filled up to `width` letters.
pub(crate) fn padded(text: &str, width: usize) -> String {
    let count = text.graphemes(true).count();
    if count >= width { text.graphemes(true).take(width).collect() } else { format!("{text}{}", " ".repeat(width - count)) }
}

#[cfg(test)]
#[path = "costs/tests.rs"]
mod tests;
