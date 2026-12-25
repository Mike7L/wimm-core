//! Who said what: the words of a transcript with their times, against the stretches in which each voice was heard.
//!
//! A quiet recording leaves about a third of its words outside every stretch. That is the usual case and no error: such
//! a word goes to the nearest stretch, else to whoever spoke before, and is never dropped.

use std::collections::{HashMap, HashSet};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

/// In seconds. A word farther than this from every stretch stays with the voice before it.
const REACH: f64 = 1.0;

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
struct Word {
    text: String,
    start: f64,
    end: f64,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
struct Span {
    speaker: String,
    start: f64,
    end: f64,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Asked {
    words: Vec<Word>,
    spans: Vec<Span>,
}

/// What one voice said without a break. Voices are numbered from 1 as they are first heard.
#[derive(Debug, Clone, PartialEq, Serialize)]
struct Turn {
    speaker: usize,
    start: f64,
    end: f64,
    text: String,
}

/// One voice alone has no turns: its transcript says it all.
pub(crate) fn answer(asked: &Asked) -> Value {
    let speakers = asked.spans.iter().map(|span| span.speaker.as_str()).collect::<HashSet<_>>().len();
    let turns = if speakers > 1 { turns(&asked.words, &asked.spans) } else { Vec::new() };
    json!({"speakers":speakers, "turns":turns})
}

fn turns(words: &[Word], spans: &[Span]) -> Vec<Turn> {
    let mut spans: Vec<&Span> = spans.iter().filter(|span| span.end > span.start).collect();
    spans.sort_by(|a, b| a.start.total_cmp(&b.start));
    let mut numbers: HashMap<&str, usize> = HashMap::new();
    let mut turns: Vec<Turn> = Vec::new();
    let mut before = spans.first().map_or("?", |span| &span.speaker);
    for word in words {
        before = speaker(word, &spans).unwrap_or(before);
        let next = numbers.len() + 1;
        let number = *numbers.entry(before).or_insert(next);
        match turns.last_mut().filter(|turn| turn.speaker == number) {
            Some(turn) => {
                turn.end = word.end;
                turn.text.push(' ');
                turn.text.push_str(&word.text);
            }
            None => turns.push(Turn { speaker: number, start: word.start, end: word.end, text: word.text.clone() }),
        }
    }
    turns
}

/// The stretch that covers most of the word, else the nearest within reach; the earlier one of two alike.
fn speaker<'a>(word: &Word, spans: &[&'a Span]) -> Option<&'a str> {
    let (mut covering, mut most): (Option<&str>, f64) = (None, 0.0);
    let (mut near, mut least): (Option<&str>, f64) = (None, f64::INFINITY);
    for span in spans {
        let overlap = word.end.min(span.end) - word.start.max(span.start);
        if overlap > 0.0 {
            if overlap > most {
                (covering, most) = (Some(span.speaker.as_str()), overlap);
            }
            continue;
        }
        let distance = if span.end <= word.start { word.start - span.end } else { span.start - word.end };
        if distance <= REACH && distance < least {
            (near, least) = (Some(span.speaker.as_str()), distance);
        }
    }
    covering.or(near)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn asked(words: &[(&str, f64, f64)], spans: &[(&str, f64, f64)]) -> Asked {
        let words = words.iter().map(|(text, start, end)| json!({"text":text, "start":start, "end":end})).collect::<Vec<_>>();
        let spans = spans.iter().map(|(speaker, start, end)| json!({"speaker":speaker, "start":start, "end":end})).collect::<Vec<_>>();
        serde_json::from_value(json!({"words":words, "spans":spans})).unwrap()
    }

    fn told(words: &[(&str, f64, f64)], spans: &[(&str, f64, f64)]) -> Vec<(usize, String)> {
        let Asked { words, spans } = asked(words, spans);
        turns(&words, &spans).into_iter().map(|turn| (turn.speaker, turn.text)).collect()
    }

    #[test]
    fn words_become_turns_of_voices_numbered_as_they_are_heard() {
        let words = [("Привет", 0.0, 0.5), ("бабушка", 0.6, 1.2), ("Здравствуй", 2.0, 2.8), ("внучек", 2.9, 3.4), ("Как", 4.0, 4.2), ("ты", 4.3, 4.5)];
        let answer = answer(&asked(&words, &[("S2", 1.8, 3.6), ("S7", 0.0, 1.5), ("S7", 3.9, 5.0)]));
        assert_eq!(answer, json!({"speakers":2, "turns":[
            {"speaker":1, "start":0.0, "end":1.2, "text":"Привет бабушка"},
            {"speaker":2, "start":2.0, "end":3.4, "text":"Здравствуй внучек"},
            {"speaker":1, "start":4.0, "end":4.5, "text":"Как ты"},
        ]}));
    }

    #[test]
    fn a_word_outside_every_stretch_is_kept() {
        let near = told(&[("раз", 0.2, 0.6), ("два", 2.3, 2.6)], &[("A", 0.0, 1.0), ("B", 3.0, 4.0)]);
        assert_eq!(near, [(1, "раз".into()), (2, "два".into())]);
        let far = told(&[("раз", 0.2, 0.6), ("два", 9.0, 9.5)], &[("A", 0.0, 1.0), ("B", 20.0, 21.0)]);
        assert_eq!(far, [(1, "раз два".into())]);
        assert_eq!(told(&[("раз", 0.0, 1.0)], &[]), [(1, "раз".into())]);
        // The first word is far from all: it goes to the first voice there is.
        assert_eq!(told(&[("раз", 0.0, 0.1), ("два", 9.0, 9.5)], &[("B", 9.0, 9.9), ("A", 5.0, 5.5)]), [(1, "раз".into()), (2, "два".into())]);
    }

    #[test]
    fn covering_more_beats_being_first_and_the_reach_is_one_second() {
        let spans = [("A", 0.0, 1.1), ("B", 1.1, 3.0)];
        assert_eq!(told(&[("да", 0.0, 0.5), ("слово", 1.0, 2.0)], &spans), [(1, "да".into()), (2, "слово".into())]);
        let after = |start: f64| told(&[("да", 0.0, 0.5), ("ну", start, start + 0.1)], &[("A", 0.0, 1.0), ("B", 2.0, 3.0), ("A", 9.0, 10.0)]).len();
        assert_eq!((after(4.0), after(4.01)), (2, 1));
    }

    #[test]
    fn one_voice_has_no_turns() {
        assert_eq!(answer(&asked(&[("да", 0.0, 0.5)], &[("A", 0.0, 1.0), ("A", 2.0, 3.0)])), json!({"speakers":1, "turns":[]}));
        assert_eq!(answer(&asked(&[("да", 0.0, 0.5)], &[])), json!({"speakers":0, "turns":[]}));
    }
}
