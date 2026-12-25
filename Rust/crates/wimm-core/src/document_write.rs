//! Writes the personal document. Every write names the text it was made from, so what another program or device wrote
//! meanwhile is never replaced, and the user's edit is refused instead.

use std::fs;
use std::path::{Path, PathBuf};

use serde::Deserialize;

use crate::document_blocks::{sha256, Document};
use crate::letters::{swift_trim, without_bom};
use crate::workspace::replace;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Save {
    file: PathBuf,
    text: String,
    /// Of the text that the new one was made from.
    expected_sha256: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ReplaceBlock {
    file: PathBuf,
    block: i64,
    text: String,
    expected_sha256: String,
    /// Of the block's Markdown: the number alone may mean another block to a caller who cuts the text otherwise.
    expected_block_sha256: String,
}

#[derive(Debug)]
pub(crate) enum Refusal {
    Changed,
    NoBlock(i64),
    Io(String),
}

impl Refusal {
    /// `wimm-cli doc replace-block` prints it, and the web panel reads it there.
    pub(crate) fn code(&self) -> &'static str {
        match self {
            Refusal::Changed => "changed_on_disk",
            Refusal::NoBlock(_) => "block_not_found",
            Refusal::Io(_) => "io_error",
        }
    }

    pub(crate) fn reason(self) -> String {
        match self {
            Refusal::Changed => "The document changed on disk. Your draft is kept. Save a copy or reload before continuing.".into(),
            Refusal::NoBlock(block) => format!("Block {block} not found"),
            Refusal::Io(reason) => reason,
        }
    }
}

/// The text of a file, without a byte order mark.
pub(crate) fn read(file: &Path) -> Result<String, String> {
    let whole = whole(file)?;
    Ok(without_bom(&whole).into())
}

/// Other bytes than UTF-8 would be lost in a write.
fn whole(file: &Path) -> Result<String, String> {
    let name = file.file_name().unwrap_or_default().to_string_lossy();
    let bytes = fs::read(file).map_err(|error| format!("{name} could not be read ({error})."))?;
    String::from_utf8(bytes).map_err(|_| format!("{name} is not UTF-8 text."))
}

/// The whole text. Answers with its SHA-256, which the next write names.
pub(crate) fn save(asked: &Save) -> Result<String, Refusal> {
    write(&asked.file, &asked.expected_sha256, |_| Ok(asked.text.clone()))
}

/// One block, and every other byte stays. Answers with the SHA-256 of the whole new text.
pub(crate) fn replace_block(asked: &ReplaceBlock) -> Result<String, Refusal> {
    write(&asked.file, &asked.expected_sha256, |text| {
        let missing = || Refusal::NoBlock(asked.block);
        let document = Document::new(text);
        let block = usize::try_from(asked.block).ok().and_then(|block| document.blocks.get(block)).ok_or_else(missing)?;
        if !is_sha256(&asked.expected_block_sha256, block.text) {
            return Err(Refusal::Changed);
        }
        Ok([&text[..block.bytes.start], &asked.text, &text[block.bytes.end..]].concat())
    })
}

fn write(file: &Path, expected: &str, edit: impl FnOnce(&str) -> Result<String, Refusal>) -> Result<String, Refusal> {
    let whole = whole(file).map_err(Refusal::Io)?;
    let text = without_bom(&whole);
    if !is_sha256(expected, text) {
        return Err(Refusal::Changed);
    }
    let next = edit(text)?;
    if next != text {
        let mark = &whole[..whole.len() - text.len()];
        replace(file, [mark, &next].concat().as_bytes()).map_err(|error| Refusal::Io(format!("The document was not written ({error}).")))?;
    }
    Ok(sha256(&next))
}

fn is_sha256(expected: &str, text: &str) -> bool {
    swift_trim(expected).to_lowercase() == sha256(text)
}

#[cfg(test)]
mod tests {
    use super::*;

    const TEXT: &str = "# Я\r\n\r\nМоя **мысль** 😀. [S1]\r\n\r\n[S1]: ../a.json\r\n";

    fn edit(file: &Path, block: i64, old: &str, new: &str) -> ReplaceBlock {
        let expected_sha256 = format!(" {} ", sha256(&read(file).unwrap()).to_uppercase());
        ReplaceBlock { file: file.into(), block, text: new.into(), expected_sha256, expected_block_sha256: sha256(old) }
    }

    #[test]
    fn an_edit_changes_one_block_and_no_other_byte() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("me.md");
        fs::write(&file, format!("\u{FEFF}{TEXT}")).unwrap();
        let sha = replace_block(&edit(&file, 1, "Моя **мысль** 😀. [S1]", "Новая\nмысль. [S1]")).unwrap();
        let next = TEXT.replace("Моя **мысль** 😀.", "Новая\nмысль.");
        assert_eq!((fs::read_to_string(&file).unwrap(), sha), (format!("\u{FEFF}{next}"), sha256(&next)));
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
    }

    #[test]
    fn what_another_program_wrote_is_never_replaced() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("me.md");
        fs::write(&file, TEXT).unwrap();
        let stale = edit(&file, 0, "# Я", "# Ты");
        let save = |expected: &str| Save { file: file.clone(), text: "Новое".into(), expected_sha256: expected.into() };
        let other = TEXT.replace("Моя", "Мои\u{306}");
        fs::write(&file, &other).unwrap();
        let refused = [
            replace_block(&stale), super::save(&save(&sha256(TEXT))), super::save(&save(" ")),
            replace_block(&edit(&file, 0, "# Ты", "x")), replace_block(&ReplaceBlock { expected_block_sha256: String::new(), ..edit(&file, 0, "# Я", "x") }),
        ];
        assert!(refused.iter().all(|refused| matches!(refused, Err(Refusal::Changed))));
        for block in [-1, 9] {
            assert_eq!(replace_block(&edit(&file, block, "", "x")).unwrap_err().reason(), format!("Block {block} not found"));
        }
        assert_eq!(fs::read_to_string(&file).unwrap(), other);
        assert_eq!(super::save(&save(&sha256(&other))).unwrap(), sha256("Новое"));
        assert_eq!(fs::read_to_string(&file).unwrap(), "Новое");
    }

    #[test]
    fn a_file_that_cannot_be_read_is_an_error() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("me.md");
        let save = Save { file: file.clone(), text: "x".into(), expected_sha256: sha256("") };
        assert!(matches!(super::save(&save), Err(Refusal::Io(_))) && !file.exists());
        fs::write(&file, b"\xFF").unwrap();
        assert!(matches!(super::save(&save), Err(Refusal::Io(_))));
        assert_eq!(fs::read(&file).unwrap(), b"\xFF");
    }
}
