//! What a model call cost, from the owner's own price list (`config/model_prices.json`, dollars for a million
//! tokens). The rates are not compiled in: they change, and an old one here would look right. A model without a row
//! has no price, which is not the same as free.

use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;
use std::{fs, io};

use chrono::NaiveDate;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use crate::registry_edit::pretty;
use crate::sidecar::write_atomically;
use crate::Store;

/// The counters of one call, as its provider gave them. A missing one is unknown, not zero.
#[derive(Debug, Clone, Copy, Default, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Usage {
    /// `cached` and `audio` are parts of it.
    pub(crate) input: Option<i64>,
    /// Without `thoughts`, which are billed like it.
    pub(crate) output: Option<i64>,
    pub(crate) total: Option<i64>,
    pub(crate) cached: Option<i64>,
    pub(crate) audio: Option<i64>,
    pub(crate) thoughts: Option<i64>,
}

impl Usage {
    fn named(&self) -> [(&'static str, Option<i64>); 6] {
        [("tokens_in", self.input), ("tokens_out", self.output), ("tokens_total", self.total),
         ("tokens_cached_in", self.cached), ("tokens_audio", self.audio), ("tokens_thoughts", self.thoughts)]
    }

    /// `None` when nothing was counted.
    pub(crate) fn known(self) -> Option<Usage> {
        self.named().iter().any(|(_, count)| count.is_some()).then_some(self)
    }

    /// As the event log holds them. Another name would lose the calls logged before it.
    pub(crate) fn attributes(&self) -> Map<String, Value> {
        self.named().into_iter().filter_map(|(name, count)| Some((name.into(), json!(count?.to_string())))).collect()
    }

    pub(crate) fn of_attributes(attributes: &HashMap<String, String>) -> Option<Usage> {
        let count = |name: &str| attributes.get(name)?.parse().ok();
        Usage {
            input: count("tokens_in"), output: count("tokens_out"), total: count("tokens_total"),
            cached: count("tokens_cached_in"), audio: count("tokens_audio"), thoughts: count("tokens_thoughts"),
        }.known()
    }

    /// The hidden reasoning, and whether it is only what an older record's total leaves over.
    pub(crate) fn reasoning(&self) -> (i64, bool) {
        if let Some(count) = self.thoughts {
            return (count, false);
        }
        let (Some(total), Some(input), Some(output)) = (self.total, self.input, self.output) else { return (0, false) };
        let rest = total.saturating_sub(input).saturating_sub(output);
        if rest > 0 { (rest, true) } else { (0, false) }
    }
}

#[derive(Debug, Clone, Copy, Deserialize)]
struct Price {
    input: f64,
    output: f64,
    /// These two cost as much as `input` when the provider has no price of their own for them.
    audio_input: Option<f64>,
    cached_input: Option<f64>,
}

#[derive(Debug, Clone, Deserialize)]
pub(crate) struct Table {
    /// Which rates a report was made with.
    pub(crate) version: String,
    models: BTreeMap<String, Price>,
}

/// In dollars, as it is billed.
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize)]
pub(crate) struct Cost {
    text_input: f64,
    cached_input: f64,
    audio_input: f64,
    output: f64,
    thoughts: f64,
}

impl Cost {
    pub(crate) fn total(&self) -> f64 {
        self.text_input + self.cached_input + self.audio_input + self.output + self.thoughts
    }
}

pub(crate) fn file(store: &Store) -> PathBuf {
    store.base_dir().join("config/model_prices.json")
}

fn bytes(store: &Store) -> Result<Option<Vec<u8>>, String> {
    match fs::read(file(store)) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(unreadable(store, &error)),
    }
}

fn unreadable(store: &Store, error: &dyn std::fmt::Display) -> String {
    format!("The price table {} cannot be read: {error}", file(store).display())
}

impl Table {
    /// `None` when there is no such file.
    pub(crate) fn read(store: &Store) -> Result<Option<Table>, String> {
        let table = |bytes: Vec<u8>| serde_json::from_slice(&bytes).map_err(|error| unreadable(store, &error));
        bytes(store)?.map(table).transpose()
    }

    pub(crate) fn len(&self) -> usize {
        self.models.len()
    }

    /// The row of that name, else the longest name that the model's begins with: providers add dates and `-preview`.
    fn of(&self, model: &str) -> Option<&Price> {
        let name = model.to_lowercase();
        let family = || self.models.iter().filter(|(key, _)| name.starts_with(&key.to_lowercase())).max_by_key(|(key, _)| key.chars().count());
        self.models.get(model).or_else(|| family().map(|(_, price)| price))
    }

    pub(crate) fn has(&self, model: &str) -> bool {
        self.of(model).is_some()
    }

    pub(crate) fn cost(&self, usage: &Usage, model: &str) -> Option<Cost> {
        let price = self.of(model)?;
        let (cached, audio) = (usage.cached.unwrap_or(0), usage.audio.unwrap_or(0));
        let text = usage.input.map_or(0, |input| input.saturating_sub(audio).saturating_sub(cached).max(0));
        let paid = |count: i64, rate: f64| count as f64 * rate / 1e6;
        Some(Cost {
            text_input: paid(text, price.input),
            cached_input: paid(cached, price.cached_input.unwrap_or(price.input)),
            audio_input: paid(audio, price.audio_input.unwrap_or(price.input)),
            output: paid(usage.output.unwrap_or(0), price.output),
            thoughts: paid(usage.reasoning().0, price.output),
        })
    }
}

/// Adds a row of zeros for each model that has none, to be filled in by hand: a total of nothing is seen to be wrong,
/// a guessed one is not. What the owner wrote stays, and a list that cannot be read is not replaced. Answers with the
/// number of rows.
pub(crate) fn add_rows<'a>(store: &Store, models: impl IntoIterator<Item = &'a str>, today: NaiveDate) -> Result<usize, String> {
    let before = bytes(store)?;
    let mut list = json!({"currency":"USD", "source":"Fill in from the provider's pricing page; USD per 1M tokens.", "models":{}});
    if let Some(before) = &before {
        serde_json::from_slice::<Table>(before).map_err(|error| unreadable(store, &error))?;
        list = serde_json::from_slice(before).map_err(|error| unreadable(store, &error))?;
    }
    list["version"] = json!(today.to_string());
    let rows = list["models"].as_object_mut().ok_or_else(|| unreadable(store, &"it has no list of models"))?;
    for model in models {
        rows.entry(model).or_insert_with(|| json!({"input":0, "output":0}));
    }
    let count = rows.len();
    let path = file(store);
    let not_written = |error: io::Error| format!("The price table {} was not written: {error}", path.display());
    fs::create_dir_all(store.base_dir().join("config")).map_err(not_written)?;
    if bytes(store)? != before {
        return Err(format!("The price table {} changed meanwhile, so it was not written.", path.display()));
    }
    let mode = fs::metadata(&path).ok().map(|now| now.permissions());
    write_atomically(&path, pretty(&list, 0).as_bytes(), mode).map_err(not_written)?;
    Ok(count)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn table(models: Value) -> Table {
        serde_json::from_value(json!({"version":"2026-12-01", "currency":"USD", "models":models})).unwrap()
    }

    #[test]
    fn a_call_is_billed_by_its_parts() {
        let table = table(json!({"gemini-3":{"input":1, "output":10, "audio_input":4, "cached_input":0.5}, "plain":{"input":2, "output":3}}));
        let usage = Usage { input: Some(1_000_000), output: Some(100_000), total: Some(1_150_000), cached: Some(200_000), audio: Some(300_000), thoughts: None };
        let cost = table.cost(&usage, "gemini-3").unwrap();
        assert_eq!(cost, Cost { text_input: 0.5, cached_input: 0.1, audio_input: 1.2, output: 1.0, thoughts: 0.5 });
        assert!((cost.total() - 3.3).abs() < 1e-9);
        let plain = table.cost(&usage, "plain").unwrap();
        assert_eq!((plain.cached_input, plain.audio_input), (0.4, 0.6), "at the rate of the input");
        let more_parts_than_input = Usage { input: Some(1), audio: Some(5), ..Usage::default() };
        assert_eq!(table.cost(&more_parts_than_input, "plain").unwrap().text_input, 0.0);
        assert_eq!(table.cost(&usage, "other"), None);
    }

    #[test]
    fn the_longest_name_that_fits_gives_the_price() {
        let row = |input: i64| json!({"input":input, "output":0});
        let table = table(json!({"gemini":row(1), "Gemini-3-flash":row(2), "gemini-3-flash-lite":row(3)}));
        let price = |model: &str| table.of(model).map(|price| price.input);
        assert_eq!(price("gemini-3-flash-preview"), Some(2.0));
        assert_eq!(price("gemini-3-flash-lite-2026"), Some(3.0));
        assert_eq!(price("GEMINI-9"), Some(1.0));
        assert_eq!(price("claude"), None);
    }

    #[test]
    fn reasoning_is_what_was_reported_or_what_the_total_leaves() {
        let usage = |total, thoughts| Usage { input: Some(10), output: Some(5), total, thoughts, ..Usage::default() }.reasoning();
        assert_eq!(usage(Some(40), Some(7)), (7, false));
        assert_eq!(usage(Some(40), None), (25, true));
        assert_eq!(usage(Some(15), None), (0, false));
        assert_eq!(usage(None, None), (0, false));
    }

    #[test]
    fn counters_come_back_from_the_log_as_they_went() {
        let usage = Usage { input: Some(3), audio: Some(2), ..Usage::default() };
        assert_eq!(Value::Object(usage.attributes()), json!({"tokens_in":"3", "tokens_audio":"2"}));
        let logged = HashMap::from([("tokens_in".to_string(), "3".to_string()), ("tokens_audio".into(), "2".into()), ("tokens_out".into(), "?".into())]);
        assert_eq!(Usage::of_attributes(&logged), Some(usage));
        assert_eq!(Usage::of_attributes(&HashMap::from([("tokens_out".into(), "1.5".into())])), None);
    }

    #[test]
    fn new_rows_leave_what_the_owner_wrote() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        let day = |text: &str| text.parse().unwrap();
        let read = || serde_json::from_slice::<Value>(&fs::read(file(&store)).unwrap()).unwrap();
        assert!(Table::read(&store).unwrap().is_none());
        assert_eq!(add_rows(&store, ["b", "a"], day("2026-12-01")), Ok(2));
        assert_eq!(read()["models"], json!({"a":{"input":0, "output":0}, "b":{"input":0, "output":0}}));
        assert_eq!(Table::read(&store).unwrap().unwrap().version, "2026-12-01");

        let own = json!({"version":"1", "currency":"EUR", "source":"моё", "models":{"a":{"input":2, "output":3, "note":"весна"}}});
        fs::write(file(&store), own.to_string()).unwrap();
        assert_eq!(add_rows(&store, ["a", "c"], day("2026-12-02")), Ok(2));
        assert_eq!(read(), json!({"version":"2026-12-02", "currency":"EUR", "source":"моё",
                                  "models":{"a":{"input":2, "output":3, "note":"весна"}, "c":{"input":0, "output":0}}}));

        for broken in ["", "{\"version\":\"1\",", "[]", r#"{"version":"1","models":{"a":{"input":"2"}}}"#] {
            fs::write(file(&store), broken).unwrap();
            assert!(add_rows(&store, ["a"], day("2026-12-03")).is_err());
            assert!(Table::read(&store).is_err());
            assert_eq!(fs::read_to_string(file(&store)).unwrap(), broken);
        }
    }
}
