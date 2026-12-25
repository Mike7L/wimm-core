//! A packet as one Markdown page, for a secretary that reads files in order and not `input.json`.
//! Every note stands in it whole.
use std::collections::{BTreeMap, HashSet};
use std::fmt::Write;

use serde_json::Value;

use crate::document::Snapshot;
use crate::letters::swift_trim;

pub(crate) struct Page<'a> {
    pub(crate) run: &'a str,
    /// What the model gets as `input.json`.
    pub(crate) input: &'a Value,
    pub(crate) document: &'a Snapshot,
    /// The document's path in its workspace, for an input that does not name it.
    pub(crate) name: &'a str,
    pub(crate) policy: &'a str,
    /// For a model that gets nothing but this text: also the previews that otherwise have their own file.
    pub(crate) is_alone: bool,
}

impl Page<'_> {
    pub(crate) fn text(&self) -> String {
        let input = self.input;
        let sources = list(input, "sources");
        let mut page = format!("# Пакет секретаря {}\n\nПрочитай файл целиком. Если инструмент обрезал вывод, дочитай оставшиеся строки.\n\n", self.run);
        page += &format!("Документ: {} · источников в порции: {}", input["document"].as_str().unwrap_or(self.name), sources.len());
        for (name, label) in [("remaining", "ждут после этой порции"), ("response_format", "формат ответа")] {
            if let Some(value) = input.get(name) {
                page += &format!(" · {label}: {value}");
            }
        }
        page += "\n\n";
        let previews = previews(input);
        let is_apart = !sources.is_empty() && !self.is_alone;
        if is_apart && !previews.is_empty() {
            page += "Превью крупных источников для отдельной сортировки: `oversize-previews.md`.\n\n";
        }
        page += &format!("## Правила и формат ответа\n\n{}\n\n", swift_trim(self.policy));
        if !is_apart {
            page += &previews;
        }
        if let Some(cards) = input["voice_cards"].as_object().filter(|cards| !cards.is_empty()) {
            let cards: BTreeMap<&String, &str> = cards.iter().map(|(id, name)| (id, name.as_str().unwrap_or_default())).collect();
            let rows: Vec<String> = cards.iter().map(|(id, name)| format!("- `[{id}]` {name}")).collect();
            page += &format!("## Голоса (voice_cards: id карточки → человек)\n\n{}\n\n", rows.join("\n"));
        }
        for source in sources {
            let id = text(source, "source");
            page += &format!("===== источник {id} =====\n\n{}\n===== конец источника {id} =====\n\n", without_usual_lines(text(source, "full_text")));
        }
        let queue = text(input, "review_queue");
        if !queue.is_empty() {
            page += &format!("## Очередь вопросов (secretary/review_queue.md)\n\n{}\n\n", swift_trim(queue));
        }
        let outline = list(input, "outline");
        if !outline.is_empty() {
            let mut rows: Vec<String> = outline.iter().map(|row| format!("- `{}` {}", text(row, "id"), text(row, "title"))).collect();
            if input["outline_truncated"] == true {
                rows.push("\nОглавление обрезано: остальное через `secretary read RUN --outline`.".into());
            }
            page += &format!("## Оглавление документа (id блока → заголовок)\n\n{}\n\n", rows.join("\n"));
        }
        self.blocks(&mut page);
        page
    }

    fn blocks(&self, page: &mut String) {
        let blocks = list(self.input, "document_blocks");
        if blocks.is_empty() {
            return;
        }
        *page += "## Блоки документа\n\nПуть указан один раз для группы блоков. ID раздела подходит для `secretary read RUN --section`. \
                  Строка `〔b…〕` открывает блок.\n\n";
        let labels = self.labels(blocks.iter().map(|block| text(block, "id")).collect());
        let mut above = None;
        for block in blocks {
            let id = text(block, "id");
            let label = labels.get(id);
            if let Some(label) = label.filter(|_| label != above) {
                let _ = write!(page, "{label}\n\n");
            }
            let _ = write!(page, "〔{id}〕\n{}\n", text(block, "text"));
            above = label;
        }
    }

    /// The headings over each block, also those that are not in the packet.
    fn labels(&self, wanted: HashSet<&str>) -> BTreeMap<&str, String> {
        let mut above: Vec<(&str, usize, &str)> = Vec::new();
        let mut labels = BTreeMap::new();
        for (block, heading) in self.document.all.iter().zip(&self.document.parsed) {
            if let Some(heading) = heading {
                above.retain(|(_, depth, _)| *depth < heading.depth);
                above.push((&block.id, heading.depth, heading.line.get(heading.depth + 1..).unwrap_or_default()));
            }
            if let Some((section, ..)) = above.last().filter(|_| wanted.contains(block.id.as_str())) {
                let path: Vec<&str> = above.iter().map(|(.., title)| *title).collect();
                labels.insert(block.id.as_str(), format!("Раздел `{section}` · {}", path.join(" → ")));
            }
        }
        labels
    }
}

/// The beginning and the end of notes too long for a packet; empty when there are none.
pub(crate) fn previews(input: &Value) -> String {
    let rows = list(input, "oversize_previews");
    if rows.is_empty() {
        return String::new();
    }
    let mut out = String::from("## Превью крупных источников\n\nТолько начало и конец. Допустимо отметить `not_a_note` или пропустить.\n\n");
    for row in rows {
        let (Some(id), Some(head), Some(tail)) = (row["source"].as_str(), row["head"].as_str(), row["tail"].as_str()) else { continue };
        let size = row.get("total_bytes").map(Value::to_string).unwrap_or_default();
        out += &format!("### {id} · {} · {size} Б\n\nНачало\n\n{head}\n\nКонец\n\n{tail}\n\n", text(row, "file"));
    }
    out
}

/// A note without the lines at its head that say only what is usual.
fn without_usual_lines(note: &str) -> String {
    const USUAL: &str = " default status blocks omitted (empty barcodes/detected data, no layout record, no MLX description, \
                         no diagnostic issues); visual accuracy unverified";
    let mut is_head = true;
    let lines = note.split('\n').filter_map(|line| {
        is_head = is_head && !line.starts_with("--- ");
        if !is_head {
            return Some(line.to_owned());
        }
        if line.starts_with("device: ") || line.starts_with("mark: ") || line == "text_scope: all_available_text"
            || line == "refined: unedited fallback copy; every word appears in the text below, omitted"
        {
            return None;
        }
        match line.strip_suffix(USUAL).filter(|_| line.starts_with("image_status: ")) {
            Some(status) => Some(format!("{status} default image statuses omitted; visual accuracy unverified")),
            None => Some(line.to_owned()),
        }
    });
    lines.collect::<Vec<_>>().join("\n")
}

fn list<'a>(value: &'a Value, name: &str) -> &'a [Value] {
    value[name].as_array().map_or(&[], Vec::as_slice)
}

fn text<'a>(value: &'a Value, name: &str) -> &'a str {
    value[name].as_str().unwrap_or_default()
}
