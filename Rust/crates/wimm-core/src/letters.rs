//! Letters written as two characters: macOS file names and many PDF texts spell
//! `й` as `и` and U+0306. Comparisons join them; the text shown stays as written.

use std::borrow::Cow;

use icu_normalizer::ComposingNormalizerBorrowed;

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
    Cow::Owned(composed(text).collect())
}

/// The characters of `compose(text)`, one by one.
pub(crate) fn composed(text: &str) -> impl Iterator<Item = char> + '_ {
    let mut chars = text.chars().peekable();
    std::iter::from_fn(move || {
        let mut letter = chars.next()?;
        while let Some(whole) = chars.peek().and_then(|mark| joined(letter, *mark)) {
            letter = whole;
            chars.next();
        }
        Some(letter)
    })
}

/// One spelling for names that mean the same file, and for Swift's idea of equal texts.
pub(crate) fn nfc(text: &str) -> Cow<'_, str> {
    ComposingNormalizerBorrowed::new_nfc().normalize(text)
}

/// An accent or another mark written after its letter, which Swift counts as part of the word.
/// The ranges of combining marks for European scripts, not the whole Unicode category.
pub(crate) fn is_mark(c: char) -> bool {
    matches!(c, '\u{300}'..='\u{36F}' | '\u{483}'..='\u{489}' | '\u{1AB0}'..='\u{1AFF}'
        | '\u{1DC0}'..='\u{1DFF}' | '\u{20D0}'..='\u{20FF}' | '\u{FE00}'..='\u{FE0F}' | '\u{FE20}'..='\u{FE2F}')
}

/// Swift's `trimmingCharacters(in: .whitespacesAndNewlines)`: Unicode White_Space and
/// U+200B, which `str::trim` leaves.
pub(crate) fn swift_trim(text: &str) -> &str {
    text.trim_matches(|c: char| c.is_whitespace() || c == '\u{200B}')
}

/// Swift's `String(data:encoding: .utf8)` drops one leading U+FEFF and no more.
pub(crate) fn without_bom(text: &str) -> &str {
    text.strip_prefix('\u{FEFF}').unwrap_or(text)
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
