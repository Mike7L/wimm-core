//! What goes into a secretary's packet beside the notes: the document's blocks that belong to
//! them, the open questions about those blocks and the names behind voice cards. No model and
//! no index: words are counted anew for every packet.
//! Checked against Swift's frozen answers in `tests/packet_parity.rs`.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs;
use std::path::Path;
use std::sync::LazyLock;

use serde_json::{json, Map, Value};
use unicode_segmentation::UnicodeSegmentation;

use crate::document::{is_word, open_numbers, terms, Snapshot, LINE_ENDS};
use crate::letters::{is_mark, nfc, swift_trim};

type Words = HashSet<String>;

// MARK: - Blocks of the document

/// Frequent words that stand in many blocks and name no topic.
static FUNCTION_STEMS: LazyLock<Words> = LazyLock::new(|| {
    "будет если есть него можно свою более пока когда меня один себе возможно должен другие много после сказал \
     также этого этот этой этом очень нужно надо тоже чтобы даже было были была своей своих между через здесь \
     теперь всегда никогда снова сразу сама может могу хочу хочет весь всех всем того тому какой какая какие \
     такой такая такие просто вообще тогда where with that this from have what when there their about would \
     could should into than then they them were"
        .split_whitespace()
        .map(stem)
        .collect()
});

/// Russian inflects; the first five letters match «Марина» and «Марину».
fn stem(word: &str) -> String {
    word.chars().take(5).collect()
}

fn log2_of(count: usize) -> f64 {
    (2.0 + count as f64).log2()
}

/// The blocks for these notes, in the document's order and within `limit` bytes. First those that cite one of `ids`, then
/// the document's start, then each note's own best block, so that a long note does not crowd out a
/// short one; the chapters every pass needs; and what shares words with all the notes together.
/// `own` holds each note's words, `pooled` those of the whole packet.
pub(crate) fn choose(document: &Snapshot, ids: &[String], own: &[Words], pooled: &Words, limit: usize) -> Vec<usize> {
    let blocks = &document.all;
    let tokens: Vec<Words> = blocks.iter().map(|block| words(&block.text).iter().map(|word| stem(word)).collect()).collect();
    let mut frequency: HashMap<&str, usize> = HashMap::new();
    for word in tokens.iter().flatten() {
        *frequency.entry(word).or_default() += 1;
    }
    let found_in = |word: &str| frequency.get(word).copied().unwrap_or(0);
    // In a fixed order: a sum's last bit depends on it and decides between equal blocks.
    let telling = |words: &Words| -> BTreeSet<String> {
        let stems = words.iter().map(|word| stem(word));
        stems.filter(|word| !FUNCTION_STEMS.contains(word) && found_in(word) <= (blocks.len() / 10).max(3)).collect()
    };
    let mut postings: HashMap<&str, Vec<usize>> = HashMap::new();
    for (index, words) in tokens.iter().enumerate().filter(|(index, _)| !document.definitions[*index]) {
        for word in words {
            postings.entry(word).or_default().push(index);
        }
    }

    let mut shared: HashMap<usize, usize> = HashMap::new();
    for index in telling(pooled).iter().filter_map(|word| postings.get(word.as_str())).flatten() {
        *shared.entry(*index).or_default() += 1;
    }
    let ids: HashSet<String> = ids.iter().map(|id| id.to_lowercase()).collect();
    let mut ranked: Vec<(usize, i64)> = Vec::new();
    for (index, block) in blocks.iter().enumerate().filter(|(index, _)| !document.definitions[*index]) {
        // By length: a long block should not win only by holding more words.
        let density = shared.get(&index).copied().unwrap_or(0) as f64 / log2_of(tokens[index].len());
        let score = if index < 8 { 200 } else { 0 }
            + if is_required(&block.section) { 190 } else { 0 }
            + if cites(&block.text, &ids) { 600 } else { 0 }
            + ((density * 10.0).round() as i64).min(50);
        if score > 0 {
            ranked.push((index, score));
        }
    }
    ranked.sort_by_key(|(index, score)| (-score, *index));

    // Up to two blocks a note, whose shared rare words weigh about two telling ones.
    let least = 1.6 * (blocks.len() as f64 / 4.0).max(2.0).ln();
    let weight = |word: &str| (blocks.len() as f64 / (1 + found_in(word)) as f64).ln();
    let best: Vec<Vec<usize>> = own
        .iter()
        .map(|words| {
            let mut weights: BTreeMap<usize, f64> = BTreeMap::new();
            for word in &telling(words) {
                for index in postings.get(word.as_str()).into_iter().flatten() {
                    *weights.entry(*index).or_default() += weight(word);
                }
            }
            let enough = weights.into_iter().filter(|(_, weight)| *weight >= least);
            let mut scored: Vec<(usize, f64)> = enough.map(|(at, weight)| (at, weight / log2_of(tokens[at].len()))).collect();
            scored.sort_by(|a, b| b.1.total_cmp(&a.1).then(a.0.cmp(&b.0)));
            scored.into_iter().take(2).map(|(index, _)| index).collect()
        })
        .collect();
    // Shorter blocks first: a long one must not cost several notes their topic.
    let round = |number: usize| {
        let mut round: Vec<usize> = best.iter().filter_map(|best| best.get(number).copied()).collect();
        round.sort_by_key(|index| blocks[*index].text.encode_utf16().count());
        round
    };
    let of = |fits: &dyn Fn(usize, i64) -> bool| -> Vec<usize> {
        ranked.iter().filter(|(index, score)| fits(*index, *score)).map(|(index, _)| *index).collect()
    };
    let order = [
        of(&|_, score| score >= 600),
        of(&|index, score| (200..600).contains(&score) && index < 8),
        round(0),
        of(&|index, score| (190..600).contains(&score) && index >= 8),
        round(1),
        of(&|_, score| score < 190),
    ];

    let (mut chosen, mut bytes) = (BTreeSet::new(), 0);
    for index in order.into_iter().flatten() {
        // The match before its neighbours, or they could take the last bytes from it.
        for at in [Some(index), index.checked_sub(1), Some(index + 1)].into_iter().flatten() {
            let Some(block) = blocks.get(at).filter(|_| !document.definitions[at] && !chosen.contains(&at)) else { continue };
            if bytes + block.text.len() <= limit {
                bytes += block.text.len();
                chosen.insert(at);
            }
        }
    }
    chosen.into_iter().collect()
}

/// Chapters that every pass sees.
fn is_required(section: &str) -> bool {
    let section = section.to_lowercase();
    ["вопросы и наблюдения", "основания", "последняя известная картина"].iter().any(|name| section.contains(name))
}

/// Whether `[S12]` stands in the text, in either case.
fn cites(text: &str, ids: &HashSet<String>) -> bool {
    let mut open = None;
    for (at, byte) in text.bytes().enumerate() {
        match byte {
            b'[' => open = Some(at + 1),
            b']' if open.take().is_some_and(|from| ids.contains(&text[from..at].to_lowercase())) => return true,
            _ => {}
        }
    }
    false
}

/// Adds the paragraphs of the open matters a note names («по D12 — сделано»): a matter is closed
/// only when its paragraph is in the packet.
pub(crate) fn add_named_matters(document: &Snapshot, texts: &[&str], chosen: &mut Vec<usize>) {
    let named: HashSet<i64> = texts.iter().flat_map(|text| named_matters(text)).collect();
    if named.is_empty() {
        return;
    }
    let is_named = |index: &usize| {
        !document.definitions[*index] && open_numbers(&document.all[*index].text).iter().any(|number| named.contains(number))
    };
    chosen.extend((0..document.all.len()).filter(is_named));
    chosen.sort_unstable();
    chosen.dedup();
}

/// The blocks as the model gets them. A section is named only where it changes and the block is
/// not that heading itself.
pub(crate) fn blocks(document: &Snapshot, chosen: &[usize]) -> Value {
    let mut before: Option<&str> = None;
    let blocks = chosen.iter().map(|index| {
        let block = &document.all[*index];
        let mut shown = Map::from_iter([("id".into(), json!(block.id)), ("text".into(), json!(block.text))]);
        if before != Some(&block.section) && !lines(&block.text).any(|line| !line.is_empty() && line == block.section) {
            shown.insert("section".into(), json!(block.section));
        }
        before = Some(&block.section);
        Value::Object(shown)
    });
    blocks.collect()
}

/// Every heading of the document, cut to 160 characters.
pub(crate) fn outline(document: &Snapshot) -> Value {
    let headings = document.all.iter().zip(&document.parsed).filter_map(|(block, heading)| Some((block, heading.as_ref()?)));
    headings.map(|(block, heading)| json!({"id":block.id, "title":first(&heading.line, 160)})).collect()
}

/// Than so many characters, as Swift counts them.
pub(crate) fn is_longer(text: &str, count: usize) -> bool {
    first(text, count).len() < text.len()
}

/// The first characters, as Swift counts them.
pub(crate) fn first(text: &str, count: usize) -> &str {
    text.grapheme_indices(true).nth(count).map_or(text, |(end, _)| &text[..end])
}

// MARK: - Words of a note

/// The words of a text. One word with an accent can be spelled in two ways, and a stress mark over a
/// Russian vowel belongs to no spelling: Swift knew the former and took a stressed word for another one.
pub(crate) fn words(text: &str) -> Words {
    let text = nfc(text);
    if text.contains(is_mark) { terms(&text.replace(is_mark, "")) } else { terms(&text) }
}

/// The words of a note's own texts, without the service lines every note shares (`speech: failed`,
/// `--- transcript ---`).
pub(crate) fn evidence_terms(text: &str) -> Words {
    let own: Vec<&str> = lines(text).filter(|line| !is_service(line)).collect();
    words(&own.join("\n"))
}

/// As Swift's `^(--- .* ---.*|[a-z_]+(\[[^\]]*\])?: .*|\(no text\))$` finds them: `.` is no line
/// end, and `$` also stands before the last one.
fn is_service(line: &str) -> bool {
    let line = line.strip_suffix("\r\n").or_else(|| line.strip_suffix(LINE_ENDS)).unwrap_or(line);
    let is_one_line = |text: &str| !text.contains(LINE_ENDS);
    if line == "(no text)" || line.strip_prefix("--- ").is_some_and(|rest| rest.contains(" ---") && is_one_line(rest)) {
        return true;
    }
    let name = line.bytes().take_while(|byte| byte.is_ascii_lowercase() || *byte == b'_').count();
    let rest = &line[name..];
    let value = rest.strip_prefix('[').and_then(|rest| rest.split_once(']')).map_or(rest, |(_, rest)| rest);
    name > 0 && value.strip_prefix(": ").is_some_and(is_one_line)
}

/// Swift splits at a line feed alone: with the CR before it, it is one character.
fn lines(text: &str) -> impl Iterator<Item = &str> {
    let mut rest = Some(text);
    std::iter::from_fn(move || {
        let text = rest?;
        let end = text.match_indices('\n').map(|(at, _)| at).find(|at| !text[..*at].ends_with('\r'));
        rest = end.map(|end| &text[end + 1..]);
        Some(&text[..end.unwrap_or(text.len())])
    })
}

/// About `limit` bytes of the beginning and of the end, cut at line ends where there is one near.
pub(crate) fn partial_view(text: &str, limit: usize) -> (&str, &str) {
    if text.len() <= 2 * limit {
        return (text, "");
    }
    let bytes = text.as_bytes();
    let line_end = |from: usize, to: usize| bytes[from..to].iter().rposition(|byte| *byte == b'\n').map(|at| from + at + 1);
    let head = line_end(limit / 2, limit).unwrap_or_else(|| text.floor_char_boundary(limit));
    let from = text.len() - limit;
    let next_line = bytes[from..text.len() - limit / 2].iter().position(|byte| *byte == b'\n').map(|at| from + at + 1);
    (&text[..head], &text[next_line.unwrap_or_else(|| text.ceil_char_boundary(from))..])
}

// MARK: - Numbers in a text

/// `58` when digits stand here, after one space at most, and no letter follows them. A character nobody
/// sees may follow: Swift then found no number.
fn number_at(text: &str) -> Option<i64> {
    let text = text.strip_prefix(char::is_whitespace).unwrap_or(text);
    let digits = text.bytes().take_while(u8::is_ascii_digit).count();
    let ends = !text[digits..].starts_with(|c: char| c.is_alphabetic() || c.is_ascii_digit() || c == '_' || is_mark(c));
    text[..digits].parse().ok().filter(|_| ends)
}

/// What follows `word`, written in either case.
fn after<'a>(text: &'a str, word: &str) -> Option<&'a str> {
    let mut rest = text.chars();
    let is_same = word.chars().all(|letter| rest.next().is_some_and(|c| c.to_lowercase().eq([letter])));
    is_same.then(|| rest.as_str())
}

/// The text from each place where a word begins. A mark belongs to the character before it, which
/// for `✔️` is no letter.
fn word_starts(text: &str) -> impl Iterator<Item = &str> {
    let mut before = ' ';
    text.char_indices().filter_map(move |(at, c)| {
        let starts = !is_word(before) && is_word(c);
        if !is_mark(c) {
            before = c;
        }
        starts.then(|| &text[at..])
    })
}

/// Open matters a note names: «D12», «Д12», «по дэ 12». «Дело» is no sign of one. Any character but a
/// letter or a digit may stand before the word.
fn named_matters(text: &str) -> Vec<i64> {
    let mut before = ' ';
    text.char_indices()
        .filter_map(|(at, c)| {
            let starts = !std::mem::replace(&mut before, c).is_alphanumeric();
            starts.then(|| ["d", "дэ", "д"].iter().find_map(|word| number_at(after(&text[at..], word)?)))?
        })
        .collect()
}

/// Questions a note names: «Q58», «по ку 58», «вопрос номер 58».
fn named_questions(text: &str) -> Vec<i64> {
    word_starts(text)
        .filter_map(|text| {
            if let Some(number) = ["q", "ку", "кью"].iter().find_map(|word| number_at(after(text, word)?)) {
                return Some(number);
            }
            let rest = after(text, "вопрос")?.trim_start_matches(char::is_alphabetic);
            let number = rest.trim_start();
            if number.len() == rest.len() {
                return None;
            }
            let after_word = after(number, "номер").filter(|rest| rest.starts_with(char::is_whitespace));
            number_at(after_word.or_else(|| number.strip_prefix('№')).unwrap_or(number).trim_start())
        })
        .collect()
}

/// `[Q58]` markers.
fn placed_questions(text: &str) -> impl Iterator<Item = i64> + '_ {
    text.match_indices("[Q").filter_map(|(at, start)| {
        let rest = &text[at + start.len()..];
        rest[..rest.find(']')?].parse().ok().filter(|_| rest.starts_with(|c: char| c.is_ascii_digit()))
    })
}

// MARK: - Open questions

/// The part of the queue under «Открытые вопросы», or all of it.
fn open_questions(queue: &str) -> &str {
    let starts = |from: usize, heading: &'static str| {
        let at = queue[from..].match_indices(heading).map(move |(at, _)| from + at);
        at.into_iter().find(|at| *at == 0 || queue[..*at].ends_with(LINE_ENDS))
    };
    let Some(start) = starts(0, "## Открытые вопросы") else { return queue };
    let Some(end) = queue[start..].find('\n') else { return queue };
    &queue[start..starts(start + end + 1, "## ").unwrap_or(queue.len())]
}

/// `- Q58. …`, also `- **Q58. …**`.
fn question_number(line: &str) -> Option<i64> {
    let blank = [' ', '\t'];
    let item = line.trim_start_matches(blank).strip_prefix('-')?;
    let text = item.trim_start_matches(blank);
    let number = text.strip_prefix("**").unwrap_or(text).strip_prefix('Q')?.split_once('.')?.0;
    let is_number = text.len() < item.len() && number.bytes().all(|byte| byte.is_ascii_digit());
    number.parse().ok().filter(|_| is_number)
}

/// The open questions one packet carries. A question marked `[Q58]` in the document travels with
/// its paragraph, or comes when a note names its number; one without a marker has no place yet
/// and comes too. The rest is only counted: a long queue never stops a pass.
///
/// Over `limit` bytes they come in this order: paragraph in the packet, named by a note, no marker.
pub(crate) fn questions(queue: &str, document: &Snapshot, chosen: &[usize], texts: &[&str], limit: usize) -> String {
    let open = open_questions(queue);
    let chosen: HashSet<usize> = chosen.iter().copied().collect();
    let (mut placed, mut present) = (HashSet::<i64>::new(), HashSet::<i64>::new());
    for (index, block) in document.all.iter().enumerate() {
        let found: Vec<i64> = placed_questions(&block.text).collect();
        placed.extend(&found);
        if chosen.contains(&index) {
            present.extend(found);
        }
    }
    let named: HashSet<i64> = texts.iter().flat_map(|text| named_questions(text)).collect();

    // A question with its deeper lines (its continuation, the answers to choose from), or one other line.
    let mut items: Vec<(Option<i64>, Vec<&str>)> = Vec::new();
    let mut owner: Option<(usize, usize)> = None;
    for line in lines(open) {
        let text = line.trim_start_matches([' ', '\t']);
        let indent = line.len() - text.len();
        if !text.is_empty() {
            if let Some((index, _)) = owner.filter(|(_, own)| indent > *own) {
                items[index].1.push(line);
                continue;
            }
            owner = None;
        }
        let number = question_number(line);
        items.push((number, vec![if text.is_empty() { "" } else { line }]));
        if number.is_some() {
            owner = Some((items.len() - 1, indent));
        }
    }

    let size = |index: usize| items[index].1.iter().map(|line| line.len() + 1).sum::<usize>();
    let mut used: usize = (0..items.len()).filter(|index| items[*index].0.is_none()).map(size).sum();
    let (mut waiting, mut unfit) = (0, 0);
    let mut ranked: Vec<(u8, usize)> = Vec::new();
    for (index, (number, _)) in items.iter().enumerate() {
        match number {
            None => {}
            Some(number) if present.contains(number) => ranked.push((0, index)),
            Some(number) if named.contains(number) => ranked.push((1, index)),
            Some(number) if placed.contains(number) => waiting += 1,
            Some(_) => ranked.push((2, index)),
        }
    }
    ranked.sort_unstable();
    let mut shown = HashSet::new();
    for (_, index) in ranked {
        if used + size(index) <= limit {
            used += size(index);
            shown.insert(index);
        } else {
            unfit += 1;
        }
    }
    if waiting + unfit == 0 {
        return open.to_string();
    }

    let mut kept: Vec<&str> = Vec::new();
    for (index, (number, lines)) in items.iter().enumerate() {
        if number.is_none() || shown.contains(&index) {
            for line in lines {
                if !(line.is_empty() && kept.last().is_some_and(|last| last.is_empty())) {
                    kept.push(line);
                }
            }
        }
    }
    let mut note = Vec::new();
    if waiting > 0 {
        note.push(format!("Не показано вопросов: {waiting}. Каждый стоит пометкой `**[Q…]**` у абзаца, которого нет в этом пакете, и придёт вместе с ним."));
    }
    if unfit > 0 {
        note.push(format!("Не поместилось в пакет вопросов: {unfit}."));
    }
    format!("{}\n\n{}\n", swift_trim(&kept.join("\n")), note.join(" "))
}

// MARK: - Voices

/// Names for the card ids on the notes' `voices:` lines, from the people cards beside the document
/// (`me.people.json`). An id without a card stays a bare id.
pub(crate) fn voice_cards(texts: &[&str], document: &Path) -> Map<String, Value> {
    let is_card = |id: &str| id.strip_prefix('P').is_some_and(|digits| !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit()));
    let ids: HashSet<&str> = texts
        .iter()
        .flat_map(|text| text.split('\n').take(40).filter(|line| line.starts_with("voices: ")))
        .flat_map(|line| line.split('[').skip(1))
        .map(|part| part.split(']').next().unwrap_or_default())
        .filter(|id| is_card(id))
        .collect();
    if ids.is_empty() {
        return Map::new();
    }
    let root: Value =
        fs::read(document.with_extension("people.json")).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default();
    let cards = root["cards"].as_array().filter(|cards| cards.iter().all(Value::is_object));
    let named = cards.into_iter().flatten().filter_map(|card| {
        let id = card["id"].as_str().filter(|id| ids.contains(id))?;
        let relation = card["relation"].as_str().map(|relation| format!(" — {relation}")).unwrap_or_default();
        Some((id.to_string(), json!(first(&format!("{}{relation}", card["canonical"].as_str()?), 160))))
    });
    named.collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The texts chosen for notes with these ids and texts.
    fn chosen(document: &str, ids: &[&str], notes: &[&str], limit: usize) -> Vec<String> {
        let document = Snapshot::new(document);
        let ids: Vec<String> = ids.iter().map(|id| id.to_string()).collect();
        let own: Vec<Words> = notes.iter().map(|note| words(note)).collect();
        let pooled = own.iter().flatten().cloned().collect();
        let blocks = choose(&document, &ids, &own, &pooled, limit);
        let texts: Vec<String> = blocks.iter().map(|&block| document.all[block].text.to_string()).collect();
        assert!(texts.iter().map(String::len).sum::<usize>() <= limit);
        texts
    }

    fn has(texts: &[String], part: &str) -> bool {
        texts.iter().any(|text| text.contains(part))
    }

    #[test]
    fn a_block_that_cites_a_note_comes_before_the_documents_start() {
        let text = format!("# Документ\n\n{}## Тема\n\nСтарый факт [S42].\n\nДругой факт [s420] и [S42 ].\n\n[S42]: ../recordings/a.meta.json\n", "Общий фон.\n\n".repeat(50));
        let texts = chosen(&text, &["S42"], &[""], 160);
        assert!(has(&texts, "Старый факт"));
        assert!(!has(&texts, "[S42]: "), "a definition is no context");
    }

    #[test]
    fn the_chapters_every_pass_needs_beat_repeated_words() {
        let sections: String = (0..80).map(|n| format!("## Раздел {n}\n\nНет существенных сведений; прежний фон.\n\n")).collect();
        let text = format!("# Документ\n\nВводная.\n\n{sections}## Вопросы и наблюдения\n\nОткрытых вопросов нет.\n\n## Основания\n\nУчтён один источник.\n\n");
        let texts = chosen(&text, &[], &["сведений"], 2000);
        assert!(has(&texts, "Открытых вопросов нет.") && has(&texts, "Учтён один источник."));
        assert!(texts.iter().filter(|text| text.contains("прежний фон")).count() < 5);
    }

    /// Forty blocks share words with the text of a screenshot, one chapter only with a short voice note, in other forms.
    #[test]
    fn a_short_note_keeps_its_topic_beside_a_long_one() {
        let screens: Vec<String> = (0..40).map(|n| ["alpha", "bravo", "charlie", "delta", "echo"].map(|word| format!("{n}{word}")).join(" ")).collect();
        let sections: String = screens.iter().enumerate().map(|(n, words)| format!("#### Экран {n}\n\n{words}.\n\n")).collect();
        let text = format!("# Документ\n\nВводная.\n\n{sections}#### Недатированный поход на балет\n\nВарвары после балета было страшно.\n\n");
        let (screenshot, voice) = (screens.join(" "), "Это сказала Варвара, что больше на балет не пойдёт, испугалась");
        assert!(!has(&chosen(&text, &[], &[&format!("{screenshot} {voice}")], 600), "балета"), "as one note the screenshot crowds it out");
        let texts = chosen(&text, &[], &[&screenshot, voice], 600);
        assert!(has(&texts, "Варвары после балета") && has(&texts, "поход на балет"), "with its heading");
    }
}
