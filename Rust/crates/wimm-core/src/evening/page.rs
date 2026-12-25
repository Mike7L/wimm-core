//! The evening note as its window shows it: a title, and sections under `## `.

use serde::{Deserialize, Serialize};

use super::PROMPTS;
use crate::letters::{nfc, swift_trim};

/// The day's notes, line by line.
pub(super) const DIGEST: &str = "День";
/// Whatever else the user thinks. It stays the last section.
pub(super) const THOUGHTS: &str = "Мысли";

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Section {
    /// Empty for what stands before the first heading.
    pub(super) heading: String,
    pub(super) body: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Page {
    pub(super) title: String,
    pub(super) sections: Vec<Section>,
}

impl Page {
    pub(super) fn parse(markdown: &str) -> Page {
        let mut title = String::new();
        let mut before = Vec::new();
        let mut sections: Vec<(&str, Vec<&str>)> = Vec::new();
        for line in markdown.split('\n') {
            if let Some(heading) = line.strip_prefix("## ") {
                sections.push((within_line(heading), Vec::new()));
            } else if let Some((_, body)) = sections.last_mut() {
                body.push(line);
            } else if let Some(named) = line.strip_prefix("# ").filter(|_| title.is_empty()) {
                title = within_line(named).into();
            } else {
                before.push(line);
            }
        }
        let section = |heading: &str, lines: Vec<&str>| Section { heading: heading.into(), body: swift_trim(&lines.join("\n")).into() };
        let lead = Some(section("", before)).filter(|lead| !lead.body.is_empty());
        Page { title, sections: lead.into_iter().chain(sections.into_iter().map(|(heading, body)| section(heading, body))).collect() }
    }

    pub(super) fn markdown(&self) -> String {
        let mut parts = vec![format!("# {}", self.title)];
        parts.extend(self.sections.iter().map(|Section { heading, body }| match (heading.as_str(), body.as_str()) {
            ("", body) => body.into(),
            (heading, "") => format!("## {heading}"),
            (heading, body) => format!("## {heading}\n\n{body}"),
        }));
        parts.join("\n\n") + "\n"
    }

    pub(super) fn body(&self, heading: &str) -> Option<&str> {
        self.sections.iter().find(|section| same(&section.heading, heading)).map(|section| section.body.as_str())
    }

    /// A question that was not there yet goes before the thoughts, the digest before everything that has a heading, and
    /// what has none before all: further down it would belong to the heading above it.
    pub(super) fn set(&mut self, heading: &str, body: &str) {
        let body = swift_trim(body).to_string();
        if let Some(section) = self.sections.iter_mut().find(|section| same(&section.heading, heading)) {
            section.body = body;
            return;
        }
        let place = match heading {
            THOUGHTS => None,
            "" => Some(0),
            DIGEST => self.sections.iter().position(|section| !section.heading.is_empty()),
            _ => self.sections.iter().position(|section| same(&section.heading, THOUGHTS)),
        };
        self.sections.insert(place.unwrap_or(self.sections.len()), Section { heading: heading.into(), body });
    }

    /// Two pages of one evening in one, and nothing that the user wrote on either is lost. A digest that nobody edited says
    /// only what the library does, so it gives way: `made` and `made_there` are the digests as they were made.
    pub(super) fn joined(mut self, there: Page, made: Option<&str>, made_there: Option<&str>) -> Page {
        let is_made = |page: &Page, made: Option<&str>| page.body(DIGEST).zip(made).is_some_and(|(body, made)| same(body, made));
        let has_digest = |page: &Page| page.body(DIGEST).is_some_and(|body| !body.is_empty());
        let mut page = there;
        if page.title.is_empty() {
            page.title = self.title.clone();
        }
        if is_made(&page, made_there) && has_digest(&self) {
            page.set(DIGEST, "");
        } else if is_made(&self, made) && has_digest(&page) {
            self.set(DIGEST, "");
        }
        if page.sections.is_empty() {
            page.sections = self.sections;
            return page;
        }
        for Section { heading, body } in self.sections {
            // Two sections can have one heading.
            if page.sections.iter().any(|there| same(&there.heading, &heading) && holds(&there.body, &body)) {
                continue;
            }
            let there = page.body(&heading).unwrap_or_default();
            let joined = if holds(&body, there) {
                body
            } else if same(&heading, DIGEST) {
                let is_new = |line: &&str| line.trim().is_empty() || !there.lines().any(|known| same(known, line));
                let lines: Vec<&str> = body.lines().filter(is_new).collect();
                format!("{there}\n{}", swift_trim(&lines.join("\n")))
            } else {
                format!("{there}\n\n{body}")
            };
            page.set(&heading, &joined);
        }
        page
    }

    /// A question that was passed over is not written down. A heading of the user's own stays: it is what he wrote.
    pub(super) fn without_skipped(mut self) -> Page {
        let is_question = |heading: &str| heading.is_empty() || PROMPTS.iter().any(|question| same(question, heading));
        self.sections.retain(|section| !section.body.is_empty() || !is_question(&section.heading));
        self
    }
}

/// Swift's idea of the same text.
pub(super) fn same(a: &str, b: &str) -> bool {
    nfc(a) == nfc(b)
}

/// Whether the paragraphs of `part` stand in `text` already.
fn holds(text: &str, part: &str) -> bool {
    part.is_empty() || nfc(&format!("\n\n{text}\n\n")).contains(nfc(&format!("\n\n{part}\n\n")).as_ref())
}

/// Swift's `trimmingCharacters(in: .whitespaces)`: the ends of lines stay, a `\r` too.
fn within_line(text: &str) -> &str {
    let is_end = |c: char| matches!(c, '\n'..='\r' | '\u{85}' | '\u{2028}' | '\u{2029}');
    text.trim_matches(|c: char| (c.is_whitespace() && !is_end(c)) || c == '\u{200B}')
}
