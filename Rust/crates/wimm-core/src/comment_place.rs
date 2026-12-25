//! Where a comment sits. It keeps the words it was made on and a little of the text around them, so it is found again
//! after edits elsewhere, and among equal words at the right ones. What draws the text counts in UTF-16 units.

use std::borrow::Cow;
use std::cell::OnceCell;
use std::collections::HashSet;
use std::ops::Range;

use serde::{Deserialize, Serialize};
use unicode_properties::{GeneralCategory, UnicodeGeneralCategory};
use unicode_segmentation::UnicodeSegmentation;

use crate::comments::Thread;
use crate::document::LINE_ENDS;
use crate::document_blocks::{is_long, lowered, utf16, words, Document, Kind};
use crate::letters::{is_mark, nfc, swift_trim};

/// UTF-16 units kept on each side of the marked words.
const AROUND: usize = 32;

#[derive(Debug, Default, Deserialize, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Anchor {
    pub(crate) quote: String,
    pub(crate) prefix: String,
    pub(crate) suffix: String,
}

impl Anchor {
    /// On a selection, in UTF-16 units. `None` for one that is not in the text. Half a character becomes U+FFFD.
    pub(crate) fn on(text: &str, selection: Range<usize>) -> Option<Anchor> {
        let units: Vec<u16> = text.encode_utf16().collect();
        let part = |range: Range<usize>| Some(String::from_utf16_lossy(units.get(range)?));
        Some(Anchor {
            quote: part(selection.clone())?,
            prefix: part(selection.start.saturating_sub(AROUND)..selection.start)?,
            suffix: part(selection.end..units.len().min(selection.end + AROUND))?,
        })
    }

    fn of(thread: &Thread) -> Anchor {
        let part = |part: &Option<String>| part.clone().unwrap_or_default();
        Anchor { quote: part(&thread.root.quote), prefix: part(&thread.root.prefix), suffix: part(&thread.root.suffix) }
    }
}

/// Where the words of each comment stand in the text, in UTF-16 units: the place and the length.
pub(crate) fn ranges(text: &str, anchors: &[Anchor]) -> Vec<Option<(usize, usize)>> {
    let place = Place::new(text);
    let range = |anchor: &Anchor| {
        let found = Sought::new(anchor)?.find(&place)?;
        Some((utf16(&text[..found.start]), utf16(&text[found])))
    };
    anchors.iter().map(range).collect()
}

/// An anchor, ready to be looked for in many texts.
struct Sought {
    exact: Anchor,
    /// Without markup and spaces.
    bare: Anchor,
}

impl Sought {
    /// `None` without words to look for.
    fn new(anchor: &Anchor) -> Option<Sought> {
        let exact = Anchor { quote: composed(&anchor.quote).into(), prefix: anchor.prefix.clone(), suffix: anchor.suffix.clone() };
        let bare = |text: &str| Bare::new(text).text;
        let bare = Anchor { quote: bare(&anchor.quote), prefix: bare(&anchor.prefix), suffix: bare(&anchor.suffix) };
        (!swift_trim(&anchor.quote).is_empty()).then_some(Sought { exact, bare })
    }

    /// The words as they are written, else without markup and spaces: they were marked in the text as it is shown,
    /// and the text looked through may be its Markdown.
    fn find(&self, place: &Place) -> Option<Range<usize>> {
        if let Some(found) = best(&place.composed, &self.exact) {
            return Some(place.written(found.start)..place.written(found.end));
        }
        let bare = place.bare.get_or_init(|| Bare::new(place.text));
        Some(bare.written(best(&bare.text, &self.bare)?))
    }
}

/// A text to look through. What is made of it is made once for all comments.
struct Place<'a> {
    text: &'a str,
    composed: Cow<'a, str>,
    bare: OnceCell<Bare>,
}

impl<'a> Place<'a> {
    fn new(text: &'a str) -> Place<'a> {
        Place { text, composed: composed(text), bare: OnceCell::new() }
    }

    /// Where a place of `composed` is in the text as written.
    fn written(&self, at: usize) -> usize {
        if matches!(self.composed, Cow::Borrowed(_)) {
            return at;
        }
        let mut left = at;
        letters(self.text).take_while(|letter| left.checked_sub(nfc(letter).len()).map(|rest| left = rest).is_some()).map(str::len).sum()
    }
}

/// A text without spaces and Markdown's marks, in small letters.
struct Bare {
    text: String,
    /// Where each letter begins in it, and which bytes of the original it was.
    from: Vec<(usize, Range<usize>)>,
}

impl Bare {
    fn new(original: &str) -> Bare {
        let mut hidden = unseen(original).into_iter().peekable();
        let mut bare = Bare { text: String::new(), from: Vec::new() };
        for (at, letter) in original.grapheme_indices(true) {
            while hidden.next_if(|range| range.end <= at).is_some() {}
            let is_mark = ["*", "_", "`", "~", "[", "]", "•", "#", ">"].contains(&letter);
            if is_mark || letter.starts_with(char::is_whitespace) || hidden.peek().is_some_and(|range| range.contains(&at)) {
                continue;
            }
            bare.from.push((bare.text.len(), at..at + letter.len()));
            bare.text.push_str(&nfc(&lowered(letter)));
        }
        bare
    }

    fn written(&self, found: Range<usize>) -> Range<usize> {
        let letter = |at: usize| &self.from[self.from.partition_point(|(start, _)| *start <= at) - 1].1;
        letter(found.start).start..letter(found.end - 1).end
    }
}

/// What the text as it is shown does not have: where a link leads, and the mark that begins a list's item. In order,
/// none over another.
fn unseen(text: &str) -> Vec<Range<usize>> {
    let mut hidden: Vec<Range<usize>> = Vec::new();
    for (at, _) in text.match_indices("](") {
        let target = &text[at + 2..];
        let end = target.find(|c: char| c == ')' || c.is_whitespace()).filter(|end| target[*end..].starts_with(')'));
        if let Some(end) = end.filter(|_| hidden.last().is_none_or(|last| last.end <= at)) {
            hidden.push(at + 1..at + end + 3);
        }
    }
    let mut done = 0;
    for at in std::iter::once(0).chain(text.match_indices(LINE_ENDS).map(|(at, end)| at + end.len())) {
        let line = text[at..].trim_start();
        let number = line.trim_start_matches(is_digit);
        let after = match line.len() - number.len() {
            0 => line.strip_prefix(['-', '+', '*']),
            _ => number.strip_prefix(['.', ')']),
        };
        // The blanks after a mark belong to it, with the lines they end.
        if let Some(after) = after.filter(|after| at >= done && after.starts_with(char::is_whitespace)) {
            hidden.push(text.len() - line.len()..text.len() - after.len());
            done = text.len() - after.trim_start().len();
        }
    }
    hidden.sort_by_key(|range| range.start);
    hidden
}

fn is_digit(c: char) -> bool {
    c.general_category() == GeneralCategory::DecimalNumber
}

/// A letter with the marks written after it. A mark is no part of an emoji's sequence: `👩` is found in `👩‍💻`.
fn letters(text: &str) -> impl Iterator<Item = &str> {
    let mut rest = text;
    std::iter::from_fn(move || {
        let first = rest.chars().next()?;
        let marks = rest[first.len_utf8()..].find(|c| !joins(c)).unwrap_or(rest.len() - first.len_utf8());
        let (letter, after) = rest.split_at(first.len_utf8() + marks);
        rest = after;
        Some(letter)
    })
}

/// Belongs to the letter before it, as a skin's tone does.
fn joins(c: char) -> bool {
    is_mark(c) || matches!(c, '\u{1F3FB}'..='\u{1F3FF}')
}

/// One spelling for `й` in one character and in two.
fn composed(text: &str) -> Cow<'_, str> {
    match nfc(text) {
        Cow::Borrowed(_) => Cow::Borrowed(text),
        Cow::Owned(_) => letters(text).map(nfc).collect::<String>().into(),
    }
}

/// Every place of the words in the text, both composed. No match ends inside a letter.
fn occurrences(text: &str, words: &str) -> Vec<Range<usize>> {
    let (mut found, mut from) = (Vec::new(), 0);
    let Some(first) = words.chars().next() else { return found };
    while let Some(at) = text[from..].find(words) {
        let (start, end) = (from + at, from + at + words.len());
        let is_whole = !text[end..].starts_with(joins);
        from = if is_whole { end } else { start + first.len_utf8() };
        if is_whole {
            found.push(start..end);
        }
    }
    found
}

/// The place of the anchor's words with the most of its text around them, the first one of equals.
fn best(text: &str, anchor: &Anchor) -> Option<Range<usize>> {
    let mut found = occurrences(text, &anchor.quote);
    if found.len() < 2 {
        return found.pop();
    }
    let is_same = |(a, b): &(&str, &str)| nfc(a) == nfc(b);
    let around = |range: &Range<usize>| {
        let before = text[..range.start].graphemes(true).rev().zip(anchor.prefix.graphemes(true).rev()).take_while(is_same).count();
        before + text[range.end..].graphemes(true).zip(anchor.suffix.graphemes(true)).take_while(is_same).count()
    };
    found.into_iter().rev().max_by_key(around)
}

/// The block of every comment that still has one, in the threads' order. The words may have been edited: then the
/// comment stands by the paragraph that is clearly their new text, and has no exact place in it.
pub(crate) fn place(document: &Document, threads: &[Thread]) -> Vec<Option<usize>> {
    let shown: Vec<usize> = (0..document.blocks.len()).filter(|block| document.blocks[*block].kind != Kind::Hidden).collect();
    let texts: Vec<String> = shown.iter().map(|block| document.shown(*block)).collect();
    let sections: Vec<_> = shown.iter().map(|block| document.section(*block)).collect();
    let places: Vec<Place> = texts.iter().map(|text| Place::new(text)).collect();
    let traces: Vec<Trace> = texts.iter().map(|text| Trace::new(text)).collect();
    let is_same = |a: Option<&str>, b: Option<&str>| a.map(nfc) == b.map(nfc);

    let place = |thread: &Thread| {
        let is_in_section = |at: &usize| is_same(sections[*at].map(|(name, _)| name), thread.root.section.as_deref());
        let anchor = Anchor::of(thread);
        if let Some(sought) = Sought::new(&anchor) {
            let is_there = |at: &usize| sought.find(&places[*at]).is_some();
            let near = (0..shown.len()).filter(is_in_section).find(is_there);
            if let Some(at) = near.or_else(|| (0..shown.len()).find(is_there)) {
                return Some(at);
            }
        }
        // The owner's words may be what the paragraph was corrected to. An answer only speaks about it.
        let owned = thread.replies.iter().filter(|reply| reply.author == "owner").map(|reply| &reply.text);
        let said = std::iter::once(&thread.root.text).chain(owned).flatten().map(|text| Trace::new(text));
        let sought: Vec<Trace> = std::iter::once(Trace::new(&[&*anchor.prefix, &anchor.quote, &anchor.suffix].join(" "))).chain(said).collect();
        let likely = (0..shown.len()).filter(|at| document.blocks[shown[*at]].kind == Kind::Body).filter_map(|at| {
            let likeness = sought.iter().filter_map(|trace| trace.likeness(&traces[at])).max_by(f64::total_cmp)?;
            let is_titled = thread.root.heading.is_some() && is_same(sections[at].map(|(_, title)| title), thread.root.heading.as_deref());
            let is_near = thread.root.section.is_some() && is_in_section(&at) || is_titled;
            Some((at, likeness + if is_near { 0.15 } else { 0.0 }))
        });
        let mut likely: Vec<(usize, f64)> = likely.collect();
        // An overview often repeats a correction: the paragraph about it is the shorter one.
        let shortest = likely.iter().map(|(at, _)| traces[*at].words.len()).min().unwrap_or(0).max(1);
        for (at, likeness) in &mut likely {
            *likeness -= if traces[*at].words.len() >= shortest * 3 { 0.2 } else { 0.0 };
        }
        likely.sort_by(|a, b| b.1.total_cmp(&a.1));
        // Two that are alike are no answer.
        likely.first().filter(|first| likely.get(1).is_none_or(|second| first.1 - second.1 >= 0.12)).map(|(at, _)| *at)
    };
    threads.iter().map(|thread| place(thread).map(|at| shown[at])).collect()
}

/// The words of a text and which stand side by side: what is left of a paragraph after an edit.
struct Trace {
    words: HashSet<String>,
    pairs: HashSet<String>,
}

impl Trace {
    fn new(text: &str) -> Trace {
        let words = words(&readable(text));
        let is_pair = |pair: &&[String]| pair.iter().all(|word| is_long(word));
        let pairs = words.windows(2).filter(is_pair).map(|pair| pair.join(" ")).collect();
        Trace { words: words.into_iter().filter(|word| is_long(word)).collect(), pairs }
    }

    /// 0.5 to 1. A few common words, or the same ones in another order, are no likeness.
    fn likeness(&self, other: &Trace) -> Option<f64> {
        let shared = self.words.intersection(&other.words).count();
        let side_by_side = self.pairs.intersection(&other.pairs).count();
        if shared < 4 || side_by_side < 1 {
            return None;
        }
        let share = shared as f64 / self.words.len() as f64;
        let likeness = 0.75 * share + 0.25 * side_by_side as f64 / self.pairs.len().max(1) as f64;
        (share >= 0.5 && likeness >= 0.5).then_some(likeness)
    }
}

/// Without where links lead and without cited sources.
fn readable(text: &str) -> String {
    let (mut linked, mut rest) = (String::with_capacity(text.len()), text);
    while let Some(at) = rest.find("](") {
        let Some(length) = rest[at..].find(')') else { break };
        linked.push_str(&rest[..=at]);
        rest = &rest[at + length + 1..];
    }
    linked.push_str(rest);
    let (mut kept, mut rest) = (String::with_capacity(linked.len()), &linked[..]);
    while let Some(at) = rest.find("[S") {
        let after = rest[at + 2..].trim_start_matches(is_digit);
        let is_source = after.len() < rest.len() - at - 2 && after.starts_with(']');
        kept.push_str(&rest[..if is_source { at } else { at + 2 }]);
        rest = if is_source { &after[1..] } else { &rest[at + 2..] };
    }
    kept + rest
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn range(anchor: Anchor, text: &str) -> Option<(usize, usize)> {
        ranges(text, &[anchor])[0]
    }

    fn anchor(quote: &str, prefix: &str, suffix: &str) -> Anchor {
        Anchor { quote: quote.into(), prefix: prefix.into(), suffix: suffix.into() }
    }

    fn placed(text: &str, root: serde_json::Value) -> Option<String> {
        let mut thread = json!({"root":{"id":"c-1", "kind":"comment", "doc":"me.md", "author":"owner", "at":"t"}, "replies":[], "status":"open"});
        thread["root"].as_object_mut().unwrap().extend(root.as_object().unwrap().clone());
        let document = Document::new(text);
        place(&document, &[serde_json::from_value(thread).unwrap()])[0].map(|block| document.blocks[block].text.to_string())
    }

    #[test]
    fn words_are_found_by_what_stands_around_them() {
        let text = "😀 Утро: кофе. Вечер: кофе с молоком.";
        let evening = Anchor::on(text, 22..26).unwrap();
        assert_eq!(evening, anchor("кофе", "😀 Утро: кофе. Вечер: ", " с молоком."));
        assert_eq!(ranges(text, std::slice::from_ref(&evening))[0], Some((22, 4)));
        assert_eq!(range(evening, &format!("Новое начало. {text}")), Some((36, 4)));
        assert_eq!(range(anchor("кофе", "", ""), text), Some((9, 4)));
        assert_eq!(Anchor::on(text, 30..90), None);
        assert_eq!(Anchor::on("a😀b", 2..4).unwrap(), anchor("\u{FFFD}b", "a\u{FFFD}", ""));
    }

    #[test]
    fn shown_words_are_found_in_their_markdown() {
        let source = "Я **очень** люблю [горы](https://example.com) и\nморе.";
        let (start, length) = range(anchor("очень люблю горы и море", "Я ", "."), source).unwrap();
        let units: Vec<u16> = source.encode_utf16().collect();
        assert_eq!(String::from_utf16_lossy(&units[start..start + length]), "очень** люблю [горы](https://example.com) и\nморе");
        assert_eq!(range(anchor("раз два", "", ""), "1. раз\n2) два"), Some((3, 10)));
        assert_eq!(range(anchor("  ", "", ""), "  "), None);
    }

    #[test]
    fn a_letter_written_in_two_characters_is_the_same_letter() {
        assert_eq!(range(anchor("мой", "", ""), "Не мои\u{306} дом"), Some((3, 4)));
        assert_eq!(range(anchor("дом", "", ""), "Не мои\u{306} дом"), Some((8, 3)));
        assert_eq!(range(anchor("мои", "", ""), "Не мои\u{306} дом"), None);
    }

    #[test]
    fn a_comment_goes_to_its_own_section_first() {
        let text = "# Я\n\n<a id=\"work\"></a>\n## Работа\n\nПишу **код** каждый день.\n\n## Дом\n\nПишу код каждый день тоже.\n";
        assert_eq!(placed(text, json!({"section":"Дом", "quote":"код каждый день"})).unwrap(), "Пишу код каждый день тоже.");
        assert_eq!(placed(text, json!({"section":"work", "quote":"код каждый день"})).unwrap(), "Пишу **код** каждый день.");
        assert_eq!(placed("# Я\n\nДругое.", json!({"section":"Дом", "quote":"код каждый день"})), None);
    }

    #[test]
    fn an_edited_paragraph_keeps_its_comment_unless_two_are_alike() {
        let asked = json!({"section":"work", "quote":"Фотографии пляжа и столиков сделаны для макета сайта."});
        let new = "Фотографии пляжа и столиков сделаны для нового макета сайта.";
        assert_eq!(placed(&format!("## Дом\n\n{new}\n\nДругой."), asked.clone()).unwrap(), new);
        assert_eq!(placed(&format!("{new}\n\n{}", new.replace("нового", "старого")), asked), None);
        assert_eq!(placed("Теперь пишу код каждый день и делаю новый сайт.", json!({"quote":"пишу сайт"})), None);
    }

    #[test]
    fn an_answer_does_not_move_a_comment_and_the_owner_s_words_do() {
        let text = "Выбрано самостоятельное развитие приложения и других проектов.";
        let said = "Самостоятельное развитие приложения и других проектов";
        assert_eq!(placed(text, json!({"quote":"Куда двигаться?", "text":said})).unwrap(), text);
        let mut thread: Thread = serde_json::from_value(json!({"status":"open",
            "root":{"id":"c-1", "kind":"comment", "doc":"d", "author":"owner", "at":"t", "quote":"Куда двигаться?"},
            "replies":[{"id":"r-1", "kind":"reply", "doc":"d", "author":"secretary", "at":"t", "text":said}]})).unwrap();
        assert_eq!(place(&Document::new(text), std::slice::from_ref(&thread)), [None]);
        thread.replies[0].author = "owner".into();
        assert_eq!(place(&Document::new(text), &[thread]), [Some(0)]);
    }
}
