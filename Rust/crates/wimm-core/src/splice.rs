//! What the edits of a reply make of the blocks they touch. A phrase is looked for in the block as the
//! model was given it, never in text that another edit wrote.

use std::collections::BTreeMap;
use std::ops::Range;

use unicode_segmentation::UnicodeSegmentation;

use crate::document::Snapshot;

pub(crate) struct Edit {
    /// Its place in the document.
    pub(crate) block: usize,
    pub(crate) kind: Kind,
    pub(crate) text: String,
}

#[derive(PartialEq)]
pub(crate) enum Kind {
    Before,
    After,
    /// Instead of this phrase.
    Phrase(String),
    Whole,
}

/// Where the phrase stands in the block. It must stand there once.
pub(crate) fn find(phrase: &str, document: &Snapshot, block: usize) -> Result<Range<usize>, String> {
    let block = &document.all[block];
    let first = phrase.chars().next().ok_or("replace_text requires a nonempty literal match.")?;
    let start = block.text.find(phrase).ok_or_else(|| format!("Literal operation match is absent in {}.", block.id))?;
    if block.text[start + first.len_utf8()..].contains(phrase) {
        return Err(format!("Literal operation match is ambiguous in {}.", block.id));
    }
    Ok(start..start + phrase.len())
}

/// The new text of every block that the edits touch.
pub(crate) fn splice(document: &Snapshot, edits: &[Edit]) -> Result<BTreeMap<usize, String>, String> {
    let mut patches: BTreeMap<usize, Vec<(Range<usize>, String)>> = BTreeMap::new();
    for edit in edits {
        let block = &document.all[edit.block];
        let (range, text) = match &edit.kind {
            Kind::Before => (0..0, format!("{}{}", edit.text, gap(&edit.text, ""))),
            Kind::After => {
                let text = format!("{}{}", gap(&block.text, &edit.text), edit.text);
                (block.text.len()..block.text.len(), format!("{text}{}", gap(&text, "")))
            }
            Kind::Phrase(phrase) => (find(phrase, document, edit.block)?, edit.text.clone()),
            Kind::Whole => (0..block.text.len(), with_end_of(&block.text, &edit.text)),
        };
        let patches = patches.entry(edit.block).or_default();
        if patches.iter().any(|(other, _)| other.start < range.end && range.start < other.end) {
            return Err(format!("Overlapping operations in {}.", block.id));
        }
        patches.push((range, text));
    }
    let spliced = patches.into_iter().map(|(at, mut patches)| {
        // An insertion at a block's start comes before a change there.
        patches.sort_by_key(|(range, _)| (range.start, range.end));
        let original = &document.all[at].text;
        let (mut text, mut end) = (String::new(), 0);
        for (range, new) in patches {
            text.push_str(&original[end..range.start]);
            text.push_str(&new);
            end = range.end;
        }
        text.push_str(&original[end..]);
        (at, text)
    });
    Ok(spliced.collect())
}

/// The whole document with these blocks changed.
pub(crate) fn rendered(document: &Snapshot, changed: &BTreeMap<usize, String>) -> String {
    document.all.iter().enumerate().map(|(at, block)| changed.get(&at).unwrap_or(&block.text).as_str()).collect()
}

/// The line feeds still missing for a blank line between two texts. Neither loses any of its own
/// spaces: they may indent code. CR LF is one character and ends the count.
pub(crate) fn gap(before: &str, after: &str) -> &'static str {
    fn line_feeds<'a>(edge: impl Iterator<Item = &'a str>) -> usize {
        edge.take_while(|c| ["\n", "\r", " ", "\t"].contains(c)).filter(|c| *c == "\n").count()
    }
    let present = line_feeds(before.graphemes(true).rev()) + line_feeds(after.graphemes(true));
    &"\n\n"[present.min(2)..]
}

/// A block ends with the blank line after its paragraph. New text without it would run into the next block.
fn with_end_of(block: &str, text: &str) -> String {
    let own = |text: &str| -> usize {
        let end = text.graphemes(true).rev().take_while(|c| ["\n", " ", "\t"].contains(c));
        text.len() - end.map(str::len).sum::<usize>()
    };
    let end = &block[own(block)..];
    if text.ends_with(end) { text.to_string() } else { format!("{}{end}", &text[..own(text)]) }
}
