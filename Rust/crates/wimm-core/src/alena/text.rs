//! What the words of a talk mean before and after the model: her name, the closing word, a stop, a cut-in, and what of a reply is spoken.
//!
//! Speech recognition writes freely, so the rules look at whole words and forgive spaces and punctuation between them, never
//! another form of a word: «Алёной» is a mention, not an address.

use std::collections::HashSet;
use std::ops::Range;

use chrono::{Datelike, Days, NaiveDate};
use unicode_properties::{GeneralCategory, GeneralCategoryGroup, UnicodeGeneralCategory};
use unicode_segmentation::UnicodeSegmentation;

use super::Surface;
use crate::letters::{is_mark, nfc, swift_trim};

/// The model's whole reply when it decides to say nothing at a check-in.
pub(crate) const SILENT_REPLY: &str = "ТИШИНА";

/// Word starts that cut her off even as a single word: stop words and her name.
const INTERRUPT_STARTS: [&str; 8] = ["стоп", "хват", "подожд", "погод", "замолч", "перестан", "алён", "ален"];

/// A first clause shorter than this is not worth its own pause.
const FIRST_CLAUSE_MINIMUM: usize = 30;
/// With less than this left after the pause, the sentence is spoken whole.
const CLAUSE_TAIL_MINIMUM: usize = 15;

// Matching. Everything below compares single characters in lower case.

/// A letter or a digit: what a word is made of when its borders are looked for.
pub(super) fn is_letter_or_digit(c: char) -> bool {
    matches!(c.general_category_group(), GeneralCategoryGroup::Letter | GeneralCategoryGroup::Number)
}

/// One character in lower case; the few that become two stay as they are.
fn lower(c: char) -> char {
    let mut small = c.to_lowercase();
    if small.len() == 1 { small.next().unwrap_or(c) } else { c }
}

/// The rest of `text` after `word` in any case. `word` is given in lower case.
pub(super) fn after<'a>(text: &'a str, word: &str) -> Option<&'a str> {
    let mut rest = text.chars();
    word.chars().all(|expected| rest.next().is_some_and(|c| lower(c) == expected)).then(|| rest.as_str())
}

/// The rest after at least one space or line break.
pub(super) fn after_space(text: &str) -> Option<&str> {
    let rest = text.trim_start();
    (rest.len() < text.len()).then_some(rest)
}

/// The whole word at the start of `text`, in lower case, and the rest. Empty when no word starts there.
pub(super) fn first_word(text: &str) -> (String, &str) {
    let end = text.find(|c| !is_letter_or_digit(c)).unwrap_or(text.len());
    (text[..end].chars().map(lower).collect(), &text[end..])
}

/// Text after an address or a command word: without the punctuation that recognition puts between them.
pub(super) fn after_pause(text: &str) -> &str {
    swift_trim(text.trim_start_matches(|c: char| c.is_whitespace() || ",.!?:;—–-".contains(c)))
}

// Her name and the user's words to her.

/// A deliberate address, not any occurrence of the name in a note: just the name, «Эй» optional. Live recognition writes
/// «Алёна», «Алена», «Эйалёна». Other case forms and «Алёнка» are not an address.
fn address(text: &str) -> Option<Range<usize>> {
    let name = |text| {
        let rest = after(text, "алёна").or_else(|| after(text, "алена"))?;
        (!rest.starts_with(is_letter_or_digit)).then_some(rest)
    };
    let mut in_word = false;
    for (start, c) in text.char_indices() {
        if !in_word {
            let here = &text[start..];
            let called = after(here, "эй")
                .and_then(|rest| name(rest.trim_start_matches(|c: char| c.is_whitespace() || ",!.:—–-".contains(c))));
            if let Some(rest) = called.or_else(|| name(here)) {
                return Some(start..text.len() - rest.len());
            }
        }
        in_word = is_letter_or_digit(c);
    }
    None
}

/// The request after her name; empty when she was only called. None when nobody called her.
pub(crate) fn extract(text: &str) -> Option<String> {
    address(text).map(|name| after_pause(&text[name.end..]).to_owned())
}

/// The thought spoken in the same note before the address.
pub(crate) fn preface(text: &str) -> &str {
    address(text).map_or("", |name| swift_trim(&text[..name.start]))
}

/// A typed request needs no name, but «Алёна, запусти секретаря» is typed too: a leading address is dropped before the fixed
/// phrases are matched.
pub(crate) fn typed(text: &str) -> String {
    extract(text).filter(|_| preface(text).is_empty()).unwrap_or_else(|| text.to_owned())
}

/// A separate closing word, never «на приём» or a mention inside the sentence.
pub(crate) fn is_over(text: &str) -> bool {
    let is_pause = |c: char| ".!?,…".contains(c);
    let one_line_end = |c: char| matches!(c, '\n'..='\r' | '\u{85}' | '\u{2028}' | '\u{2029}');
    let text = text.strip_suffix("\r\n").or_else(|| text.strip_suffix(one_line_end)).unwrap_or(text);
    let text = text.trim_end_matches(is_pause);
    let Some((start, _)) = text.char_indices().rev().nth(4) else { return false };
    let (before, word) = text.split_at(start);
    let said = before.trim_end();
    let mut last = said.chars().rev();
    matches!(first_word(word).0.as_str(), "приём" | "прием")
        && said.len() < before.len()
        && last.next().is_some_and(is_pause)
        && last.next().is_some_and(|c| !c.is_whitespace())
}

/// A word that stops her reply. Studio hears it anywhere in the note that is being spoken. The phone hears her own voice too, so
/// there it counts only as a turn of up to three words.
pub(crate) fn is_stop(text: &str, surface: Surface) -> bool {
    let is_said = text
        .split(|c| !is_letter_or_digit(c))
        .any(|word| ["стоп", "хватит", "замолчи"].iter().any(|stop| after(word, stop) == Some("")));
    is_said && (surface == Surface::Studio || words(text).len() <= 3)
}

/// The day of an explicit past weekday, before `today`. A bare «в четверг» could be a future appointment. Live speech sometimes
/// gives «в прошлой четверг», so the endings may disagree.
pub(crate) fn past_weekday(text: &str, today: NaiveDate) -> Option<NaiveDate> {
    const DAYS: [&str; 7] = ["воскресенье", "понедельник", "вторник", "среду", "четверг", "пятницу", "субботу"];
    let words = split_words(text, char::is_alphabetic);
    let day = words.windows(2).find_map(|pair| {
        let is_past = matches!(nfc(&pair[0]).as_ref(), "прошлый" | "прошлую" | "прошлое" | "прошлой");
        DAYS.iter().position(|day| is_past && *day == pair[1])
    })?;
    let back = (today.weekday().num_days_from_sunday() as usize + 7 - day) % 7;
    today.checked_sub_days(Days::new(if back == 0 { 7 } else { back as u64 }))
}

// Cutting in while she speaks.

/// Lower-case words, letters and digits only. An accent written after its letter belongs to the word.
fn words(text: &str) -> Vec<String> {
    split_words(text, char::is_alphanumeric)
}

fn split_words(text: &str, belongs: fn(char) -> bool) -> Vec<String> {
    let small: String = text.chars().flat_map(char::to_lowercase).collect();
    let mut words = vec![String::new()];
    for letter in small.graphemes(true) {
        match words.last_mut() {
            Some(word) if letter.starts_with(belongs) => word.push_str(letter),
            Some(word) if !word.is_empty() => words.push(String::new()),
            _ => {}
        }
    }
    words.retain(|word| !word.is_empty());
    words
}

/// What the microphone heard while she speaks.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct BargeIn {
    /// The user is cutting in.
    pub is: bool,
    /// The transcript without the words that were already known to be her echo.
    pub own: String,
    /// All words of the transcript: the next `skip_words` when this was an echo.
    pub words: usize,
}

/// While she speaks the microphone hears her too, even through echo cancellation. The user is cutting in only with a stop word or
/// her name, or with at least two words that are not in her reply, compared by their first four letters. The first `skip_words`
/// words of `text` were her own echo.
pub(crate) fn is_barge_in(text: &str, reply: &str, skip_words: usize) -> BargeIn {
    let start = |word: &str| nfc(&word.graphemes(true).take(4).collect::<String>()).into_owned();
    let own = without_words(text, skip_words);
    let hers: HashSet<String> = words(reply).iter().map(|word| start(word)).collect();
    let foreign: Vec<String> = words(own).into_iter().filter(|word| !hers.contains(&start(word))).collect();
    let is_interruption = |word: &String| {
        let word = nfc(word);
        INTERRUPT_STARTS.iter().any(|start| word.strip_prefix(start).is_some_and(|rest| !rest.starts_with(is_mark)))
    };
    BargeIn {
        is: foreign.len() >= 2 || foreign.iter().any(is_interruption),
        own: own.to_owned(),
        words: words(text).len(),
    }
}

/// The transcript after its first `count` words.
fn without_words(text: &str, count: usize) -> &str {
    let (mut seen, mut in_word) = (0, false);
    for (start, letter) in text.grapheme_indices(true) {
        let is_word = letter.starts_with(char::is_alphanumeric);
        if is_word && !in_word {
            if seen == count {
                // Punctuation before the first word stays when nothing is skipped.
                return swift_trim(if count == 0 { text } else { &text[start..] });
            }
            seen += 1;
        }
        in_word = is_word;
    }
    if count == 0 { swift_trim(text) } else { "" }
}

/// What the listener heard of a reply stopped mid-way. `utf16_offset` is where the voice had got to, counted as speech synthesis
/// counts; the word under way is heard.
pub(crate) fn heard(reply: &str, utf16_offset: usize) -> String {
    let units: Vec<u16> = reply.encode_utf16().take(utf16_offset).collect();
    swift_trim(&String::from_utf16_lossy(&units)).to_owned()
}

/// Put before the next question so the model neither repeats what was heard nor takes the unheard rest as said.
pub(crate) fn interruption_note(heard: &str) -> String {
    if heard.is_empty() {
        return "[Пользователь остановил твой прошлый ответ до первых слов и его не слышал.]".to_owned();
    }
    format!("[Пользователь остановил твой прошлый ответ. Он услышал только: «{heard}». Остальное до него не дошло.]")
}

// Her reply.

/// A reply for the synthesizer of the phone: without references in brackets and without marks of formatting.
pub(crate) fn spoken(text: &str) -> String {
    let mut out = String::new();
    let mut rest = text;
    while let Some(open) = rest.find('[') {
        let inner = &rest[open + 1..];
        let end = inner.find([']', '\n']).filter(|end| inner[*end..].starts_with(']'));
        match end.filter(|end| (1..=48).contains(&inner[..*end].chars().count())) {
            Some(end) => {
                out.push_str(rest[..open].trim_end());
                rest = &inner[end + 1..];
            }
            None => {
                out.push_str(&rest[..=open]);
                rest = inner;
            }
        }
    }
    out.push_str(rest);
    out.retain(|c| !"*_#`".contains(c));
    swift_trim(&out).to_owned()
}

/// `text` without `[N:ID]`, `[b12]`, `[D2]`, several in one bracket, and without a bare note UUID, which the model sometimes writes
/// instead. References are for the screen and never read aloud.
pub(crate) fn without_citations(text: &str) -> String {
    let mut out = String::new();
    let mut at = 0;
    while at < text.len() {
        let start = text.len() - text[at..].trim_start().len();
        if let Some(end) = citation_end(text, start) {
            at = end;
            continue;
        }
        let next = start + text[start..].chars().next().map_or(0, char::len_utf8);
        out.push_str(&text[at..next]);
        at = next;
    }
    out
}

fn citation_end(text: &str, start: usize) -> Option<usize> {
    let rest = &text[start..];
    if let Some(inner) = rest.strip_prefix('[') {
        let mut rest = after_reference(inner)?;
        loop {
            if let Some(end) = rest.strip_prefix(']') {
                return Some(text.len() - end.len());
            }
            rest = after_reference(rest.trim_start().strip_prefix([',', ';'])?.trim_start())?;
        }
    }
    let id = if rest.starts_with('(') { start + 1 } else { start };
    let end = id + 36;
    let is_id = text.as_bytes().get(id..end)?.iter().enumerate().all(|(place, byte)| match place {
        8 | 13 | 18 | 23 => *byte == b'-',
        _ => byte.is_ascii_hexdigit(),
    });
    let is_alone = is_id && is_word_border(text, id) && is_word_border(text, end);
    is_alone.then(|| if text[end..].starts_with(')') { end + 1 } else { end })
}

/// The rest after one `D2`, `b12` or `N:ID`.
fn after_reference(text: &str) -> Option<&str> {
    let (rest, belongs): (&str, fn(char) -> bool) = match text.strip_prefix("N:") {
        Some(rest) => (rest, |c| c.is_ascii_alphanumeric() || c == '-'),
        None => (text.strip_prefix(['D', 'b'])?, |c| c.general_category() == GeneralCategory::DecimalNumber),
    };
    let end = rest.trim_start_matches(belongs);
    (end.len() < rest.len()).then_some(end)
}

/// A word starts or ends at `at`. Accents and invisible signs belong to the character before them.
fn is_word_border(text: &str, at: usize) -> bool {
    let joins = |c: char| {
        matches!(
            c.general_category(),
            GeneralCategory::NonspacingMark | GeneralCategory::EnclosingMark | GeneralCategory::Format
        )
    };
    let is_word = |c: char| {
        c.is_alphabetic()
            || c.general_category_group() == GeneralCategoryGroup::Mark
            || matches!(c.general_category(), GeneralCategory::DecimalNumber | GeneralCategory::ConnectorPunctuation)
    };
    let next = text[at..].chars().next();
    let before = text[..at].chars().rev().find(|c| !joins(*c));
    !next.is_some_and(joins) && next.is_some_and(is_word) != before.is_some_and(is_word)
}

/// Whether her answer waits for one. A direct offer invites a reply even when the model left out the question mark.
pub(crate) fn asks_the_user(answer: &str) -> bool {
    let spoken = without_citations(answer);
    let spoken = nfc(&spoken);
    let after_sentence = |(at, end): (usize, &str)| after_space(&spoken[at + end.len()..]);
    spoken.contains('?')
        || is_offer(&spoken)
        || spoken.match_indices(['.', '!', '?']).filter_map(after_sentence).any(is_offer)
}

fn is_offer(text: &str) -> bool {
    const PROMISES: [&str; 7] = ["могу", "соберу", "покажу", "найду", "расскажу", "проверю", "помогу"];
    let goes_on = |c: char| is_letter_or_digit(c) || is_mark(c) || c == '_';
    let ends_with_word = |text: &str, word: &str| after(text, word).is_some_and(|rest| !rest.starts_with(goes_on));
    let if_you_want = after(text, "если хочешь,").and_then(after_space).is_some_and(|rest| {
        let promise = after(rest, "я").and_then(after_space).unwrap_or(rest);
        PROMISES.iter().any(|word| ends_with_word(promise, word))
    });
    let if_you_say = || {
        let word = after_space(after(text, "если скажешь")?)?.strip_prefix('«')?;
        let end = word.find('»').filter(|end| *end > 0)?;
        after_space(word[end..].strip_prefix("»,")?).filter(|rest| ends_with_word(rest, "я"))
    };
    if_you_want || if_you_say().is_some()
}

/// Nothing to say at a check-in: an empty answer, or the agreed word with any punctuation around it.
pub(crate) fn is_silent(answer: &str) -> bool {
    let word = swift_trim_with(answer, |c| c.general_category_group() == GeneralCategoryGroup::Punctuation);
    word.is_empty() || after(word, &SILENT_REPLY.to_lowercase()) == Some("")
}

fn swift_trim_with(text: &str, also: fn(char) -> bool) -> &str {
    text.trim_matches(|c: char| c.is_whitespace() || c == '\u{200B}' || also(c))
}

/// Cuts a reply that arrives in pieces into sentences for the voice, holding the unfinished one until more comes.
///
/// A sentence ends at punctuation with a space after it, so «3.5» stays whole. The first piece may end at a pause inside the
/// sentence: the first sound waits until the whole first piece is synthesized, and a long first sentence is heard late.
#[derive(Default)]
pub(crate) struct Sentences {
    buffer: String,
    has_begun: bool,
}

impl Sentences {
    /// The sentences that `piece` completes. `is_final` gives out the rest too.
    pub(crate) fn append(&mut self, piece: &str, is_final: bool) -> Vec<String> {
        self.buffer.push_str(piece);
        let mut done: Vec<String> = Vec::new();
        if !self.has_begun {
            done.extend(self.first_clause());
        }
        while let Some(end) = sentence_end(&self.buffer) {
            done.push(self.cut(end.end));
        }
        if is_final {
            done.push(self.cut(self.buffer.len()));
        }
        done.retain(|sentence| !sentence.is_empty());
        self.has_begun |= !done.is_empty();
        done
    }

    fn cut(&mut self, end: usize) -> String {
        let rest = self.buffer.split_off(end);
        swift_trim(&std::mem::replace(&mut self.buffer, rest)).to_owned()
    }

    /// The opening clause of the first sentence, once it is long enough and enough follows it.
    fn first_clause(&mut self) -> Option<String> {
        let count = |text: &str| text.graphemes(true).count();
        let end = sentence_end(&self.buffer).map(|end| end.start);
        let head = &self.buffer[..end.unwrap_or(self.buffer.len())];
        let mut from = 0;
        while let Some(pause) = clause_end(head, from) {
            from = pause.end;
            if count(swift_trim(&head[..pause.start])) < FIRST_CLAUSE_MINIMUM {
                continue;
            }
            if end.is_some() && count(&head[pause.end..]) < CLAUSE_TAIL_MINIMUM {
                return None;
            }
            return Some(self.cut(pause.end));
        }
        None
    }
}

/// The first end of a sentence: punctuation with the space after it, or line breaks.
fn sentence_end(text: &str) -> Option<Range<usize>> {
    text.char_indices().find_map(|(start, c)| {
        let rest = &text[start + c.len_utf8()..];
        let rest = match c {
            '.' | '!' | '?' | '…' => after_space(rest)?,
            '\n' => rest.trim_start_matches('\n'),
            _ => return None,
        };
        Some(start..text.len() - rest.len())
    })
}

/// The first «, », «: », «; » or « — » from `from` on.
fn clause_end(text: &str, from: usize) -> Option<Range<usize>> {
    text[from..].char_indices().find_map(|(start, c)| {
        let rest = &text[from + start + c.len_utf8()..];
        let rest = match c {
            ',' | ':' | ';' => rest,
            _ if c.is_whitespace() => rest.strip_prefix(['—', '–'])?,
            _ => return None,
        };
        Some(from + start..text.len() - after_space(rest)?.len())
    })
}

#[cfg(test)]
mod tests;
