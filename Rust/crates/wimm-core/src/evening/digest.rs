//! The digest «День»: a line for each of the day's notes, with links to them.

use std::collections::HashSet;

use chrono::{DateTime, TimeZone};
use serde::{Deserialize, Serialize};
use unicode_segmentation::UnicodeSegmentation;

use super::page::{same, Page, DIGEST};
use crate::letters::{nfc, swift_trim};
use crate::registry::percent_decoded;

/// Pictures this close together are one line.
const ONE_WALK: i64 = 10 * 60 * 1000;
/// Titles that say nothing of a picture.
const NAMELESS: [&str; 4] = ["Screenshot", "Pasted image", "Фото", ""];

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum Kind {
    Voice,
    Text,
    Image,
    Pdf,
}

/// What the digest needs to know of a note.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct DayNote {
    /// Milliseconds.
    pub(super) date: i64,
    pub(super) title: String,
    pub(super) kind: Kind,
    /// The name of its sidecar, which links lead to.
    pub(super) sidecar: String,
    pub(super) minutes: f64,
}

/// `notes` in the order of time.
pub(super) fn lines<Tz: TimeZone>(notes: &[DayNote], zone: &Tz) -> Vec<String> {
    let mut lines = Vec::new();
    for near in notes.chunk_by(|a, b| a.kind == Kind::Image && b.kind == Kind::Image && b.date - a.date <= ONE_WALK) {
        let first = &near[0];
        let time = DateTime::from_timestamp_millis(first.date).unwrap_or_default().with_timezone(zone).naive_local().format("%H:%M");
        if first.kind == Kind::Image {
            let label = if near.len() == 1 { "Фото".to_string() } else { format!("{} фото", near.len()) };
            let links = near.iter().enumerate().map(|(at, note)| link(if at == 0 { &label } else { "·" }, &note.sidecar));
            let title = near.iter().map(|note| &note.title).find(|title| !NAMELESS.contains(&title.as_str()));
            let title = title.map(|title| format!(": {}", one_line(title))).unwrap_or_default();
            lines.push(format!("- {time} — {}{title}", links.collect::<Vec<_>>().join(" ")));
        } else {
            let mut title = one_line(&first.title);
            if first.kind == Kind::Voice && first.minutes >= 1.0 {
                title += &format!(" · {} мин", first.minutes.round());
            }
            // Brackets would end the link's text early.
            lines.push(format!("- {time} — {}", link(&title.replace('[', "(").replace(']', ")"), &first.sidecar)));
        }
    }
    lines
}

fn one_line(text: &str) -> String {
    let line = text.replace('\n', " ");
    let line = swift_trim(&line);
    match line.graphemes(true).nth(120) {
        Some(_) => line.graphemes(true).take(119).chain(["…"]).collect(),
        None => line.into(),
    }
}

/// Sidecars lie beside the evening note, so the name alone is the address.
fn link(label: &str, sidecar: &str) -> String {
    let mut address = String::new();
    for byte in sidecar.bytes() {
        if byte.is_ascii_alphanumeric() || b"!$&'()*+,-./:;=@_~".contains(&byte) {
            address.push(byte.into());
        } else {
            address += &format!("%{byte:02X}");
        }
    }
    format!("[{label}]({address})")
}

/// A spoken answer under its question: the words as heard, and the recording.
pub(super) fn answer(text: &str, sidecar: &str) -> String {
    let voice = link("голос", sidecar);
    match swift_trim(text) {
        "" => voice,
        text => format!("{text} ({voice})"),
    }
}

/// The sidecars that a text links to, each once.
pub(super) fn linked(markdown: &str) -> Vec<String> {
    let mut names: Vec<String> = Vec::new();
    let mut rest = markdown;
    while let Some((address, after)) = rest.split_once("](").and_then(|(_, after)| after.split_once(')')) {
        let address = percent_decoded(address).unwrap_or_else(|| address.into());
        if address.ends_with(".meta.json") {
            let name = address.rsplit('/').next().unwrap_or_default();
            if !names.iter().any(|known| same(known, name)) {
                names.push(name.into());
            }
        }
        rest = after;
    }
    names
}

/// What the evening note links to outside the digest, such as spoken answers: the digest does not name it again.
pub(super) fn cited(page: &Page) -> HashSet<String> {
    let bodies = page.sections.iter().filter(|section| !same(&section.heading, DIGEST)).map(|section| &section.body);
    bodies.flat_map(|body| linked(body)).map(|name| nfc(&name).into_owned()).collect()
}
