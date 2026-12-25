//! The personal document as its window, its comments and the web panel cut it: a heading, a paragraph or a hidden line
//! is a block, and a block's number is its place. A number belongs to one version of the text. `document.rs` cuts the
//! same text by blank lines alone, for models (`b12`).

use std::collections::{HashMap, HashSet};
use std::ops::Range;

use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use unicode_segmentation::UnicodeSegmentation;

use crate::document::LINE_ENDS;
use crate::letters::{is_mark, nfc, swift_trim};
use crate::open_items::trimmed;

pub(crate) struct Document<'a> {
    pub(crate) text: &'a str,
    pub(crate) blocks: Vec<Block<'a>>,
    /// `[S12]: ../Recordings/note.m4a` by its name. The last one of a name counts.
    references: HashMap<String, &'a str>,
}

pub(crate) struct Block<'a> {
    pub(crate) kind: Kind,
    pub(crate) text: &'a str,
    pub(crate) bytes: Range<usize>,
    /// Of a heading: the `<a id="…"></a>` line before it.
    anchor: Option<&'a str>,
    /// The nearest heading that this block stands under.
    under: Option<usize>,
}

#[derive(Clone, Copy, PartialEq)]
pub(crate) enum Kind {
    /// 1 to 6.
    Heading(usize),
    Body,
    /// A definition, an anchor or a comment: written in the text, not shown.
    Hidden,
}

impl<'a> Document<'a> {
    pub(crate) fn new(text: &'a str) -> Document<'a> {
        let mut document = Document { text, blocks: Vec::new(), references: HashMap::new() };
        let (mut paragraph, mut fence, mut anchor) = (None, None, None);
        let mut path: Vec<(usize, usize)> = Vec::new();
        for full in lines(text) {
            let line = swift_trim(&text[full.clone()]);
            let bytes = full.start..full.start + content(&text[full]);
            let joined = |start: Option<Range<usize>>| start.map_or(bytes.clone(), |start| start.start..bytes.end.max(start.end));
            if let Some(mark) = fence {
                paragraph = Some(joined(paragraph));
                if begins(line, mark) {
                    fence = None;
                    document.close(&mut paragraph, &path);
                }
                continue;
            }
            if let Some(mark) = ["```", "~~~"].into_iter().find(|mark| begins(line, mark)) {
                document.close(&mut paragraph, &path);
                (fence, paragraph) = (Some(mark), Some(bytes));
                continue;
            }
            let (named, defined) = (anchor_name(line), definition(line));
            let depth = line.bytes().take_while(|byte| *byte == b'#').count();
            let is_heading = (1..=6).contains(&depth) && line[depth..].starts_with(char::is_whitespace);
            if !(line.is_empty() || named.is_some() || defined.is_some() || begins(line, "<!--") || is_heading) {
                paragraph = Some(joined(paragraph));
                continue;
            }
            document.close(&mut paragraph, &path);
            if line.is_empty() {
                continue;
            }
            if !is_heading {
                if let Some((name, target)) = defined {
                    document.references.insert(nfc(name).into_owned(), target);
                }
                anchor = named.or(anchor);
                document.add(Kind::Hidden, bytes, None, &path);
                continue;
            }
            while path.last().is_some_and(|(above, _)| *above >= depth) {
                path.pop();
            }
            document.add(Kind::Heading(depth), bytes, anchor.take(), &path);
            path.push((depth, document.blocks.len() - 1));
        }
        document.close(&mut paragraph, &path);
        document
    }

    fn close(&mut self, paragraph: &mut Option<Range<usize>>, path: &[(usize, usize)]) {
        if let Some(bytes) = paragraph.take() {
            self.add(Kind::Body, bytes, None, path);
        }
    }

    fn add(&mut self, kind: Kind, bytes: Range<usize>, anchor: Option<&'a str>, path: &[(usize, usize)]) {
        self.blocks.push(Block { kind, text: &self.text[bytes.clone()], bytes, anchor, under: path.last().map(|(_, block)| *block) });
    }

    /// The section a block belongs to: the name and the title of its heading. A heading begins its own.
    pub(crate) fn section(&self, block: usize) -> Option<(&'a str, &'a str)> {
        let heading = &self.blocks[if self.blocks[block].is_heading() { block } else { self.blocks[block].under? }];
        Some((heading.anchor.unwrap_or(heading.title()), heading.title()))
    }

    /// The definitions that a block cites, each once, with what they point to.
    pub(crate) fn sources(&self, block: usize) -> Vec<(&'a str, &'a str)> {
        let (text, mut sources, mut seen, mut at) = (self.blocks[block].text, Vec::new(), HashSet::new(), 0);
        while let Some(found) = text[at..].find('[') {
            let open = at + found;
            let Some(length) = text[open + 1..].find(']') else { break };
            let (name, after) = (&text[open + 1..][..length], &text[open + length + 2..]);
            if name.is_empty() || text[..open].ends_with('!') || after.starts_with(['(', ':']) {
                at = open + 1;
                continue;
            }
            at = open + length + 2;
            if let Some(target) = self.references.get(&*nfc(name)).filter(|_| seen.insert(nfc(name))) {
                sources.push((name, *target));
            }
        }
        sources
    }

    /// A block's Markdown without the sources it cites.
    pub(crate) fn shown(&self, block: usize) -> String {
        let text = self.blocks[block].text.to_string();
        let text = self.sources(block).iter().fold(text, |text, (name, _)| text.replace(&format!("[{name}]"), ""));
        swift_trim(&text).into()
    }

    /// For the window: places are UTF-16 units of `text`, from which each block's Markdown is cut.
    pub(crate) fn view(&self) -> Value {
        let (mut at, mut units) = (0, 0);
        let blocks = self.blocks.iter().enumerate().map(|(id, block)| {
            units += utf16(&self.text[at..block.bytes.start]);
            at = block.bytes.start;
            let (kind, level) = match block.kind {
                Kind::Heading(level) => ("heading", Some(level)),
                Kind::Body => ("body", None),
                Kind::Hidden => ("hidden", None),
            };
            let mut view = json!({"id":id, "kind":kind, "start":units, "length":utf16(block.text)});
            let mut add = |key: &str, value: Option<Value>| value.map(|value| view[key] = value);
            add("level", level.map(Value::from));
            add("anchor", block.anchor.map(Value::from));
            add("under", block.under.map(Value::from));
            if block.kind != Kind::Hidden {
                add("shown", Some(self.shown(id).into()));
                add("sources", Some(json!(self.sources(id))).filter(|sources| *sources != json!([])));
            }
            view
        });
        let blocks: Vec<Value> = blocks.collect();
        let references: Map<String, Value> = self.references.iter().map(|(name, target)| (name.clone(), (*target).into())).collect();
        json!({"sha256":sha256(self.text), "text":self.text, "blocks":blocks, "references":references})
    }
}

impl<'a> Block<'a> {
    pub(crate) fn is_heading(&self) -> bool {
        matches!(self.kind, Kind::Heading(_))
    }

    pub(crate) fn title(&self) -> &'a str {
        trimmed(swift_trim(self.text).trim_start_matches('#'))
    }
}

/// Every line with its end: CR LF, LF or CR.
fn lines(text: &str) -> impl Iterator<Item = Range<usize>> + '_ {
    let mut start = 0;
    std::iter::from_fn(move || {
        let rest = text.get(start..).filter(|rest| !rest.is_empty())?;
        let length = rest.find(['\r', '\n']).map_or(rest.len(), |at| at + if rest[at..].starts_with("\r\n") { 2 } else { 1 });
        start += length;
        Some(start - length..start)
    })
}

/// The bytes of a line without its end. A line that begins with a rare line end of another kind (U+2028) loses as many
/// units at its end instead: the web panel and the window count so, and an edit must name the same block text.
fn content(line: &str) -> usize {
    let kept = line.trim_matches(LINE_ENDS);
    let mut units = utf16(kept);
    let is_within = |c: &char| units.checked_sub(c.len_utf16()).map(|left| units = left).is_some();
    if line.starts_with(kept) { kept.len() } else { line.chars().take_while(is_within).map(char::len_utf8).sum() }
}

/// `[S12]: target`
fn definition(line: &str) -> Option<(&str, &str)> {
    let (name, rest) = line.strip_prefix('[')?.split_once(']')?;
    let target = rest.strip_prefix(':')?.split_whitespace().next()?;
    (!name.is_empty()).then_some((name, target))
}

/// `<a id="work"></a>`
fn anchor_name(line: &str) -> Option<&str> {
    let rest = line.strip_prefix("<a").filter(|rest| rest.starts_with(char::is_whitespace))?;
    let (name, rest) = rest.trim_start().strip_prefix("id=\"")?.split_once('"')?;
    (!name.is_empty() && rest.trim_start() == "></a>").then_some(name)
}

/// A mark after the prefix makes another letter of its last one.
fn begins(line: &str, prefix: &str) -> bool {
    line.strip_prefix(prefix).is_some_and(|rest| !rest.starts_with(is_mark))
}

pub(crate) fn utf16(text: &str) -> usize {
    text.chars().map(char::len_utf16).sum()
}

pub(crate) fn sha256(text: &str) -> String {
    hex(&Sha256::digest(text))
}

pub(crate) fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

/// The words of a text as Swift compares them: a letter with its marks is one, and each is lowered by itself.
pub(crate) fn words(text: &str) -> Vec<String> {
    let mut words = vec![String::new()];
    for letter in lowered(text).graphemes(true) {
        match words.last_mut() {
            Some(word) if letter.starts_with(char::is_alphanumeric) => word.push_str(letter),
            Some(word) if !word.is_empty() => words.push(String::new()),
            _ => {}
        }
    }
    words.retain(|word| !word.is_empty());
    words.iter().map(|word| nfc(word).into_owned()).collect()
}

/// Whether a word has three letters or more.
pub(crate) fn is_long(word: &str) -> bool {
    word.graphemes(true).nth(2).is_some()
}

/// `str::to_lowercase` writes a Greek word's last sigma differently.
pub(crate) fn lowered(text: &str) -> String {
    text.chars().flat_map(char::to_lowercase).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cut(text: &str) -> Vec<(&'static str, &str)> {
        let document = Document::new(text);
        let kind = |block: &Block| match block.kind {
            Kind::Heading(_) => "heading",
            Kind::Body => "body",
            Kind::Hidden => "hidden",
        };
        document.blocks.into_iter().map(|block| (kind(&block), block.text)).collect()
    }

    #[test]
    fn blocks_keep_the_text_as_it_is_written() {
        let text = "# Я\r\n\r\n<a id=\"work\"></a>\r\n## Работа \r\nПишу\r\nкод.\r\n[S1]: a.json\r\n<!-- x -->\r\n";
        let found = [("heading", "# Я"), ("hidden", "<a id=\"work\"></a>"), ("heading", "## Работа "), ("body", "Пишу\r\nкод."),
                     ("hidden", "[S1]: a.json"), ("hidden", "<!-- x -->")];
        assert_eq!(cut(text), found);
        assert_eq!(cut("```\n## x\n\n[S1]: y\n```\n#нет\n~~~\nбез конца\n\n"), [("body", "```\n## x\n\n[S1]: y\n```"), ("body", "#нет"), ("body", "~~~\nбез конца\n")]);
    }

    #[test]
    fn sources_are_cited_ones_that_are_defined() {
        let document = Document::new("Раз [S1], ![S2], [S2](x), [S3] и [S1].\n\n[S1]: a\n[S2]: b");
        assert_eq!(document.sources(0), [("S1", "a")]);
        assert_eq!(document.shown(0), "Раз , ![S2], [S2](x), [S3] и .");
    }

    #[test]
    fn places_are_utf16_and_headings_know_what_they_stand_under() {
        let view = Document::new("# 😀\n\n## Б\n\nв\n\n# Г").view();
        let places: Vec<_> = view["blocks"].as_array().unwrap().iter().map(|block| (block["start"].clone(), block["length"].clone(), block.get("under").cloned())).collect();
        assert_eq!(json!(places), json!([[0, 4, null], [6, 4, 0], [12, 1, 1], [15, 3, null]]));
    }
}
