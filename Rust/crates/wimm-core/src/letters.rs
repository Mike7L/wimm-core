//! Letters written as two characters: macOS file names and many PDF texts spell
//! `й` as `и` and U+0306. Comparisons join them; the text shown stays as written.

use std::borrow::Cow;

fn joined(letter: char, mark: char) -> Option<char> {
    Some(match (letter, mark) {
        ('и', '\u{306}') => 'й',
        ('И', '\u{306}') => 'Й',
        ('е', '\u{308}') => 'ё',
        ('Е', '\u{308}') => 'Ё',
        ('і', '\u{308}') => 'ї',
        ('І', '\u{308}') => 'Ї',
        ('a', '\u{308}') => 'ä',
        ('A', '\u{308}') => 'Ä',
        ('o', '\u{308}') => 'ö',
        ('O', '\u{308}') => 'Ö',
        ('u', '\u{308}') => 'ü',
        ('U', '\u{308}') => 'Ü',
        ('e', '\u{301}') => 'é',
        ('E', '\u{301}') => 'É',
        _ => return None,
    })
}

/// `text` with the Russian, Ukrainian and German letters above, and `é`, as one
/// character each. Not the whole of Unicode NFC.
pub(crate) fn compose(text: &str) -> Cow<'_, str> {
    // Every mark above is 0xCC and one more byte in UTF-8.
    if !text.as_bytes().contains(&0xCC) {
        return Cow::Borrowed(text);
    }
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        match out.chars().next_back().and_then(|last| joined(last, c)) {
            Some(letter) => {
                out.pop();
                out.push(letter);
            }
            None => out.push(c),
        }
    }
    Cow::Owned(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn joins_two_character_letters_only() {
        assert_eq!(compose("мои\u{306} Е\u{308}ж, Mu\u{308}nchen, cafe\u{301}"), "мой Ёж, München, café");
        assert_eq!(compose("за\u{301}мок, \u{306}, n\u{303}"), "за\u{301}мок, \u{306}, n\u{303}");
        assert!(matches!(compose("мой ёж"), Cow::Borrowed(_)));
    }
}
