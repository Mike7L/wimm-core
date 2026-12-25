//! Exported packets are read by an outside agent and stay on disk: of a key (a screenshot of an
//! editor held one) only the beginning is left. Receipts still cover the text as Wimm read it.

use crate::document::is_word;

/// Every pattern in its turn, over the whole text.
pub(crate) fn masked(text: &str) -> String {
    let rules: [(Rule, &str); 5] = [
        (assigned, "[скрыто]"),
        (|text| begun(text, "AIza", 4, is_name, 12), "…[скрыто]"),
        (service_key, "…[скрыто]"),
        (|text| one_of(text, &["ghp_", "gho_", "ghu_", "ghs_", "ghr_"], is_alphanumeric, 20), "…[скрыто]"),
        (|text| one_of(text, &["xoxa-", "xoxb-", "xoxp-", "xoxr-"], |byte| is_alphanumeric(byte) || byte == b'-', 10), "…[скрыто]"),
    ];
    rules.iter().fold(text.to_owned(), |text, (rule, mark)| replaced(&text, *rule, mark))
}

/// For a text that begins with a key: the bytes that stay and those of the whole.
type Rule = fn(&[u8]) -> Option<(usize, usize)>;

fn replaced(text: &str, rule: Rule, mark: &str) -> String {
    let (mut out, mut done, mut before) = (String::with_capacity(text.len()), 0, None);
    for (at, letter) in text.char_indices() {
        let begins = letter.is_ascii_alphanumeric() || letter == '_';
        if at >= done && begins && !before.is_some_and(is_word) {
            if let Some((kept, whole)) = rule(&text.as_bytes()[at..]) {
                out.push_str(&text[done..at + kept]);
                out.push_str(mark);
                done = at + whole;
            }
        }
        before = Some(letter);
    }
    out.push_str(&text[done..]);
    out
}

fn is_alphanumeric(byte: u8) -> bool {
    byte.is_ascii_alphanumeric()
}

fn is_name(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-'
}

fn run(text: &[u8], is_part: impl Fn(u8) -> bool) -> usize {
    text.iter().take_while(|byte| is_part(**byte)).count()
}

/// `GEMINI_API_KEY = "…"`. Capitals only: `var escToken: NSObjectProtocol?` in a program is no key.
fn assigned(text: &[u8]) -> Option<(usize, usize)> {
    let name = run(text, |byte| byte.is_ascii_uppercase() || byte.is_ascii_digit() || byte == b'_');
    let spelled = std::str::from_utf8(&text[..name]).ok()?;
    ["API_KEY", "APIKEY", "SECRET", "TOKEN", "PASSWORD"].iter().find(|word| spelled.contains(**word))?;
    let sign = name + space(&text[name..]);
    text.get(sign).filter(|byte| matches!(byte, b'=' | b':'))?;
    let mut value = sign + 1;
    value += space(&text[value..]);
    let quote = &text[value..];
    value += match quote {
        [b'\\', b'"' | b'\'', ..] => 2,
        [b'"' | b'\'', ..] => 1,
        _ => 0,
    };
    let size = run(&text[value..], |byte| is_name(byte) || matches!(byte, b'.' | b'/' | b'+'));
    (size >= 12).then_some((value, value + size))
}

/// The bytes of white space, a line's end too.
fn space(text: &[u8]) -> usize {
    let valid = match std::str::from_utf8(text) {
        Ok(text) => text,
        Err(error) => std::str::from_utf8(&text[..error.valid_up_to()]).unwrap_or_default(),
    };
    valid.len() - valid.trim_start().len()
}

/// `prefix`, `shown` more bytes that stay, and at least `least` that go.
fn begun(text: &[u8], prefix: &str, shown: usize, is_part: fn(u8) -> bool, least: usize) -> Option<(usize, usize)> {
    let rest = text.strip_prefix(prefix.as_bytes())?;
    let size = run(rest, is_part);
    let kept = rest.get(..shown).filter(|kept| size >= shown + least && (shown > 2 || kept.iter().all(|byte| is_alphanumeric(*byte))))?;
    Some((prefix.len() + kept.len(), prefix.len() + size))
}

fn one_of(text: &[u8], prefixes: &[&str], is_part: fn(u8) -> bool, least: usize) -> Option<(usize, usize)> {
    prefixes.iter().find_map(|prefix| begun(text, prefix, 2, is_part, least))
}

fn service_key(text: &[u8]) -> Option<(usize, usize)> {
    one_of(text, &["sk-ant-", "sk-proj-", "sk-"], is_name, 16)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keys_keep_their_beginning_and_other_text_stays() {
        let tail = "a1B2c3D4e5F6g7H8i9J0k1";
        for (text, expected) in [
            (format!("ключ GEMINI_API_KEY=AIza{tail}."), "ключ GEMINI_API_KEY=[скрыто]".to_owned()),
            (format!("X_TOKEN : \\\"{tail}\\\""), "X_TOKEN : \\\"[скрыто]\\\"".into()),
            (format!("AIzaWxYz{tail}, AIza{tail}"), "AIzaWxYz…[скрыто], AIzaa1B2…[скрыто]".into()),
            (format!("(sk-ant-{tail}) sk-proj-{tail} sk-{tail}"), "(sk-ant-a1…[скрыто]) sk-proj-a1…[скрыто] sk-a1…[скрыто]".into()),
            (format!("ghp_{tail} xoxb-{tail}"), "ghp_a1…[скрыто] xoxb-a1…[скрыто]".into()),
        ] {
            assert_eq!(masked(&text), expected);
        }
        for text in ["var escToken: NSObjectProtocol?", "TOKEN=short", "ask-ant-a1B2c3D4e5F6g7H8i9J0k1", "жsk-a1B2c3D4e5F6g7H8i9J0k1", "", "PASSWORD:"] {
            assert_eq!(masked(text), text);
        }
        // Too short after `sk-ant-`, long enough after `sk-`.
        assert_eq!(masked("sk-ant-a1B2c3D4e5F6g7"), "sk-an…[скрыто]");
    }
}
