//! The personal document for the iPhone's notification extension: its copy that
//! the Mac publishes (`PersonalDocumentSync.swift`), read with the same reader as
//! the MCP tools and in replies that fit the phone relay.
use crate::document::{sorted, Snapshot};
use crate::letters::{swift_trim, without_bom};
use crate::phone::{one_line, start, PhoneError};
use crate::Store;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::fs;

/// The relay refuses a reply over 24 KiB.
const MAX_REPLY_BYTES: usize = 23_000;
/// Of a paragraph that is too long for a reply.
const MAX_BLOCK_BYTES: usize = 12_000;
/// Of a heading beside the text. Its block has the whole line.
const MAX_TITLE_BYTES: usize = 600;
/// The relay has no tool that reads a block by its ID, so a few are enough.
const MAX_OMITTED: usize = 20;

/// The copy and its version, nil while there is no whole one. Parsed anew for
/// every call: that is quick, and the extension keeps nothing of the document.
fn load(store: &Store) -> Option<(Snapshot, String)> {
    let folder = store.base_dir().join("PersonalDocument");
    // The app writes the text first. Until the new info follows, the two do not match.
    let info: Value = serde_json::from_slice(&fs::read(folder.join("snapshot.json")).ok()?).ok()?;
    let text = fs::read(folder.join("snapshot.md")).ok()?;
    let digest: String = Sha256::digest(&text).iter().map(|byte| format!("{byte:02x}")).collect();
    if info["sha256"] != digest.as_str() {
        return None;
    }
    let text = String::from_utf8(text).ok()?;
    Some((Snapshot::new(without_bom(&text)), digest[..12].to_string()))
}

pub(crate) fn outline(store: &Store, max_depth: Option<i64>, offset: Option<i64>) -> Value {
    let Some((document, version)) = load(store) else { return missing() };
    let depth = max_depth.unwrap_or(3).clamp(1, 6) as usize;
    let mut headings: Vec<Value> = document.headings(depth).into_iter().map(|index| document.heading(index)).collect();
    for heading in &mut headings {
        shorten(heading, "title", MAX_TITLE_BYTES);
    }
    page("headings", "title", headings, &version, offset, 18_000)
}

pub(crate) fn open_items(store: &Store, offset: Option<i64>, limit: Option<i64>) -> Value {
    let Some((document, version)) = load(store) else { return missing() };
    let mut items = document.open_items();
    for item in &mut items {
        shorten(item, "text", MAX_BLOCK_BYTES);
        // Quotes and control characters take more room in JSON.
        while sorted(item).len() > MAX_REPLY_BYTES - 1_000 && halve(item) {}
    }
    page("items", "text", items, &version, offset, limit.unwrap_or(14_000).clamp(1_000, 18_000) as usize)
}

pub(crate) fn section(
    store: &Store, sections: &[String], offset: Option<i64>, limit: Option<i64>,
) -> Result<Value, PhoneError> {
    let sections = queries(sections)?;
    let offset = offset.unwrap_or(0).max(0) as usize;
    if offset > 0 && sections.len() > 1 {
        return Err(PhoneError::InvalidRequest);
    }
    let Some((document, version)) = load(store) else { return Ok(missing()) };
    let read = |budget| {
        let mut found = document.sections(&sections, offset, budget);
        for section in found["sections"].as_array_mut().expect("sections") {
            let read = &mut section["read"];
            if read["heading"].is_object() {
                shorten(&mut read["heading"], "title", MAX_TITLE_BYTES);
            }
            for heading in read["matches"].as_array_mut().expect("matches") {
                shorten(heading, "title", MAX_TITLE_BYTES);
            }
        }
        found
    };
    let reply = fit(limit, &version, read, |reply| {
        let reads = reply["sections"].as_array_mut().expect("sections");
        if reads.len() > 1 {
            let query = reads.pop().expect("more than one")["query"].take();
            reply["not_read"].as_array_mut().expect("not_read").insert(0, query);
            return true;
        }
        let read = &mut reads[0]["read"];
        // Headings that a title could mean.
        let matches = read["matches"].as_array_mut().expect("matches");
        if !matches.is_empty() {
            let total = matches.len();
            matches.truncate(total / 2);
            if read["matches_total"].is_null() {
                read["matches_total"] = json!(total);
            }
            return true;
        }
        let blocks = read["blocks"].as_array_mut().expect("blocks");
        let cut = if blocks.len() > 1 {
            blocks.pop();
            let next = read["next_offset"].as_u64().or(read["total_blocks"].as_u64()).unwrap_or(1);
            read["next_offset"] = json!(next - 1);
            true
        } else {
            blocks.first_mut().is_some_and(halve)
        };
        read["status"] = json!("partial");
        cut
    });
    let blocks: Vec<&Value> = reply["sections"].as_array().into_iter().flatten()
        .flat_map(|section| section["read"]["blocks"].as_array().into_iter().flatten()).collect();
    Ok(answer(&reply, &blocks, "text"))
}

pub(crate) fn find(store: &Store, wanted: &[String], limit: Option<i64>) -> Result<Value, PhoneError> {
    let wanted = queries(wanted)?;
    let Some((document, version)) = load(store) else { return Ok(missing()) };
    let read = |budget| {
        let mut found = document.find(&wanted, budget);
        for report in found["reports"].as_array_mut().expect("reports") {
            let omitted = report["omitted_for_budget"].as_array_mut().expect("omitted_for_budget");
            let total = omitted.len();
            if total > MAX_OMITTED {
                omitted.truncate(MAX_OMITTED);
                report["omitted_total"] = json!(total);
            }
        }
        found
    };
    let reply = fit(limit, &version, read, |reply| {
        for report in reply["reports"].as_array_mut().expect("reports") {
            if report["status"] == "matched" {
                report["status"] = json!("partial");
            }
        }
        let blocks = reply["blocks"].as_array_mut().expect("blocks");
        if blocks.len() > 1 {
            blocks.pop();
            // Found, but in no `omitted_for_budget`: that was written before.
            reply["blocks_left_out"] = json!(reply["blocks_left_out"].as_u64().unwrap_or(0) + 1);
            return true;
        }
        blocks.first_mut().is_some_and(halve)
    });
    let blocks: Vec<&Value> = reply["blocks"].as_array().into_iter().flatten().collect();
    Ok(answer(&reply, &blocks, "text"))
}

/// One to five short names or phrases.
fn queries(asked: &[String]) -> Result<Vec<String>, PhoneError> {
    let queries: Vec<String> =
        asked.iter().map(|query| swift_trim(query).to_string()).filter(|query| !query.is_empty()).collect();
    if !(1..=5).contains(&queries.len()) || queries.iter().any(|query| query.len() > 200) {
        return Err(PhoneError::InvalidRequest);
    }
    Ok(queries)
}

/// Paths, titles and JSON itself take room beside the text that `read` counts.
/// `shrink` takes something out of a reply that is too long even with little text.
fn fit(limit: Option<i64>, version: &str, read: impl Fn(usize) -> Value, shrink: impl Fn(&mut Value) -> bool) -> Value {
    let mut budget = limit.unwrap_or(14_000).clamp(1_000, 16_000) as usize;
    loop {
        let mut reply = read(budget);
        reply["version"] = json!(version);
        if budget > 2_000 && sorted(&reply).len() > MAX_REPLY_BYTES {
            budget = (budget / 2).max(2_000);
            continue;
        }
        while sorted(&reply).len() > MAX_REPLY_BYTES && shrink(&mut reply) {}
        return reply;
    }
}

/// Whole items from `offset`, at least one.
fn page(name: &str, shown: &str, all: Vec<Value>, version: &str, offset: Option<i64>, limit: usize) -> Value {
    let offset = offset.unwrap_or(0).clamp(0, all.len() as i64) as usize;
    // The version, the total and the brackets.
    let mut bytes = 160;
    let mut end = offset;
    while end < all.len() {
        bytes += sorted(&all[end]).len() + 1;
        if end > offset && bytes > limit {
            break;
        }
        end += 1;
    }
    let mut reply = json!({"version":version, "total":all.len()});
    reply[name] = json!(&all[offset..end]);
    if end < all.len() {
        reply["next_offset"] = json!(end);
    }
    answer(&reply, &all[offset..end].iter().collect::<Vec<_>>(), shown)
}

fn shorten(block: &mut Value, field: &str, bytes: usize) {
    if let Some(text) = block[field].as_str().filter(|text| text.len() > bytes) {
        block[field] = json!(format!("{}…", start(text, bytes - 3)));
    }
}

/// False when there is little left to cut.
fn halve(block: &mut Value) -> bool {
    let bytes = block["text"].as_str().map_or(0, str::len);
    if bytes < 1_000 {
        return false;
    }
    shorten(block, "text", MAX_BLOCK_BYTES.min(bytes / 2));
    true
}

/// The finished reply for the relay, and what the notification shows of it.
fn answer(reply: &Value, items: &[&Value], shown: &str) -> Value {
    let snippets: Vec<_> =
        items.iter().take(2).filter_map(|item| item[shown].as_str()).map(|text| one_line(text, 300)).collect();
    json!({"text":sorted(reply), "count":items.len(), "snippets":snippets})
}

fn missing() -> Value {
    json!({"text":null, "count":0, "snippets":[]})
}

#[cfg(test)]
mod tests {
    use super::*;

    fn publish(document: &str) -> (tempfile::TempDir, Store) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        write(&store, document);
        (dir, store)
    }

    fn write(store: &Store, document: &str) {
        let folder = store.base_dir().join("PersonalDocument");
        fs::create_dir_all(&folder).unwrap();
        fs::write(folder.join("snapshot.md"), document).unwrap();
        let digest: String = Sha256::digest(document).iter().map(|byte| format!("{byte:02x}")).collect();
        fs::write(folder.join("snapshot.json"), json!({"kind":"personalDocument", "sha256":digest}).to_string()).unwrap();
    }

    fn reply(answer: &Value) -> Value {
        let text = answer["text"].as_str().unwrap();
        assert!(text.len() <= MAX_REPLY_BYTES, "{} bytes", text.len());
        serde_json::from_str(text).unwrap()
    }

    fn all(words: &[&str]) -> Vec<String> {
        words.iter().map(|word| word.to_string()).collect()
    }

    const DOCUMENT: &str = "\u{FEFF}# Жизнь\n\n## Дом\n\nКрасить забор **[D3]**\n\n### Сад\n\nЯблоня у забора.\n\n## Работа\n\nСчёт **[D7]**\n";

    #[test]
    fn answers_carry_a_version_a_count_and_snippets() {
        let (_dir, store) = publish(DOCUMENT);
        let answer = outline(&store, Some(2), None);
        assert_eq!((&answer["count"], &answer["snippets"]), (&json!(3), &json!(["# Жизнь", "## Дом"])));
        let version = reply(&answer)["version"].clone();
        assert_eq!(version.as_str().unwrap().len(), 12);

        let answer = section(&store, &all(&[" Дом ", "нет"]), None, None).unwrap();
        assert_eq!((&answer["count"], &answer["snippets"]), (&json!(4), &json!(["## Дом", "Красить забор **[D3]**"])));
        assert_eq!(reply(&answer)["sections"][1]["read"]["status"], "not_found");
        assert_eq!(reply(&answer)["version"], version);

        let answer = find(&store, &all(&["яблоня"]), None).unwrap();
        assert_eq!(answer["count"], 2, "with its heading");
        assert_eq!(reply(&answer)["blocks"][1]["path"], "# Жизнь › ## Дом › ### Сад");

        let answer = open_items(&store, Some(1), None);
        assert_eq!((&answer["count"], &reply(&answer)["items"][0]["number"]), (&json!(1), &json!(7)));
        assert_eq!(open_items(&store, Some(99), None)["count"], 0);
    }

    #[test]
    fn a_copy_that_is_missing_or_half_written_is_no_document() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        assert_eq!(outline(&store, None, None), missing());
        write(&store, DOCUMENT);
        fs::write(store.base_dir().join("PersonalDocument/snapshot.md"), "# Новый\n").unwrap();
        for answer in [outline(&store, None, None), open_items(&store, None, None),
                       section(&store, &all(&["Дом"]), None, None).unwrap(), find(&store, &all(&["забор"]), None).unwrap()] {
            assert_eq!(answer, missing());
        }
        write(&store, "# Новый\n");
        assert_eq!(outline(&store, None, None)["count"], 1);
    }

    #[test]
    fn wrong_requests_are_refused() {
        let (_dir, store) = publish(DOCUMENT);
        let long = "я".repeat(101);
        for wrong in [all(&[]), all(&["", " "]), all(&["1", "2", "3", "4", "5", "6"]), all(&[&long])] {
            assert_eq!(section(&store, &wrong, None, None), Err(PhoneError::InvalidRequest));
            assert_eq!(find(&store, &wrong, None), Err(PhoneError::InvalidRequest));
        }
        assert_eq!(section(&store, &all(&["Дом", "Работа"]), Some(1), None), Err(PhoneError::InvalidRequest));
    }

    #[test]
    fn every_reply_fits_the_relay() {
        let quotes = "\"кавычки\" ".repeat(3_000);
        let mut document = format!("# Всё\n\n## Большой\n\n{quotes}\n\nПосле него\n\n");
        for number in 0..400 {
            document += &format!("## Повтор\n\nДело про маяк **[D{number}]** {}\n\n", "слово ".repeat(40));
        }
        let (_dir, store) = publish(&document);

        // One paragraph over the limit: its start, and the way to the next one.
        let big = reply(&section(&store, &all(&["Большой"]), Some(1), Some(1_000)).unwrap());
        let read = &big["sections"][0]["read"];
        assert_eq!((&read["status"], &read["next_offset"]), (&json!("partial"), &json!(2)));
        assert!(read["blocks"][0]["text"].as_str().unwrap().ends_with('…'));
        // Sections that did not fit are named, not lost.
        let two = reply(&section(&store, &all(&["Всё", "Повтор", "Большой"]), None, Some(16_000)).unwrap());
        let named = two["sections"].as_array().unwrap().len() + two["not_read"].as_array().unwrap().len();
        assert_eq!(named, 3);
        // A title that 400 headings have.
        let many = reply(&section(&store, &all(&["Повтор"]), None, None).unwrap());
        assert_eq!(many["sections"][0]["read"]["status"], "ambiguous");
        assert!(many["sections"][0]["read"]["matches"].as_array().unwrap().len() > 50);
        assert_eq!(many["sections"][0]["read"]["matches_total"], 400);

        let found = reply(&find(&store, &all(&["про маяк"; 5]), Some(16_000)).unwrap());
        let report = &found["reports"][0];
        assert_eq!(report["omitted_for_budget"].as_array().unwrap().len(), MAX_OMITTED);
        assert!(report["omitted_total"].as_u64().unwrap() > 300);
        assert!(found["blocks"].as_array().unwrap().len() > 10);

        // Short paragraphs under a long heading: the paths alone are too much.
        write(&store, &format!("# Всё\n\n## {}\n\n{}", "я".repeat(80), "Маяк.\n\n".repeat(100)));
        let found = reply(&find(&store, &all(&["маяк"]), None).unwrap());
        let shown = found["blocks"].as_array().unwrap().len() as u64;
        assert_eq!((found["reports"][0]["status"].as_str(), shown + found["blocks_left_out"].as_u64().unwrap()), (Some("partial"), 101));

        // A paragraph typed as a heading, and an open matter of quotes alone.
        write(&store, &format!("# {}\n\n**[D1]** {}\n\n**[D2]** Дело\n", "я".repeat(13_000), "\"".repeat(40_000)));
        assert_eq!(reply(&outline(&store, None, None))["total"], 1);
        let read = reply(&section(&store, &all(&["b0"]), None, None).unwrap());
        assert_eq!((&read["sections"][0]["read"]["status"], &read["sections"][0]["read"]["next_offset"]), (&json!("partial"), &json!(1)));
        assert_eq!(reply(&open_items(&store, None, None))["items"].as_array().unwrap().len(), 2);
        write(&store, &document);

        for (name, wanted) in [("headings", 402), ("items", 400)] {
            let (mut seen, mut next) = (0, Some(0));
            while let Some(offset) = next {
                let page = if name == "items" { open_items(&store, Some(offset), Some(99_999)) } else { outline(&store, None, Some(offset)) };
                let page = reply(&page);
                seen += page[name].as_array().unwrap().len();
                next = page["next_offset"].as_i64();
            }
            assert_eq!(seen, wanted);
        }
    }
}
