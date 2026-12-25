use super::*;
use chrono::{FixedOffset, Timelike};
use serde_json::{json, Value};

/// Berlin in 2026: the clock changes on March 29 and October 25.
#[derive(Clone, Debug)]
struct Berlin;

impl Berlin {
    fn day(month: u32, day: u32) -> NaiveDate {
        NaiveDate::from_ymd_opt(2026, month, day).unwrap()
    }

    fn offset(summer: bool) -> FixedOffset {
        FixedOffset::east_opt(if summer { 7_200 } else { 3_600 }).unwrap()
    }
}

impl TimeZone for Berlin {
    type Offset = FixedOffset;

    fn from_offset(_: &FixedOffset) -> Berlin {
        Berlin
    }

    fn offset_from_local_date(&self, day: &NaiveDate) -> LocalResult<FixedOffset> {
        self.offset_from_local_datetime(&day.and_time(NaiveTime::MIN))
    }

    fn offset_from_local_datetime(&self, time: &NaiveDateTime) -> LocalResult<FixedOffset> {
        if time.hour() == 2 && time.date() == Berlin::day(3, 29) {
            LocalResult::None
        } else if time.hour() == 2 && time.date() == Berlin::day(10, 25) {
            LocalResult::Ambiguous(Berlin::offset(true), Berlin::offset(false))
        } else {
            LocalResult::Single(self.offset_from_utc_datetime(&(*time - TimeDelta::hours(1))))
        }
    }

    fn offset_from_utc_date(&self, day: &NaiveDate) -> FixedOffset {
        self.offset_from_utc_datetime(&day.and_time(NaiveTime::MIN))
    }

    fn offset_from_utc_datetime(&self, time: &NaiveDateTime) -> FixedOffset {
        let change = |day: NaiveDate| day.and_hms_opt(1, 0, 0).unwrap();
        Berlin::offset((change(Berlin::day(3, 29))..change(Berlin::day(10, 25))).contains(time))
    }
}

fn asked(more: Value) -> Asked {
    let mut asked = json!({"days":30, "group_by":"operation", "limit":20});
    asked.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
    serde_json::from_value(asked).unwrap()
}

fn now(text: &str) -> DateTime<Berlin> {
    text.parse::<DateTime<Utc>>().unwrap().with_timezone(&Berlin)
}

fn event(at: &str, model: &str, attributes: Value) -> Value {
    json!({"v":1, "event_id":"e", "timestamp":at, "kind":"llm", "phase":"response", "model":model, "provider":"gemini", "attributes":attributes})
}

fn library(lines: &[String]) -> (tempfile::TempDir, Store) {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::at(dir.path());
    fs::create_dir_all(log_folder(&store)).unwrap();
    fs::write(log_folder(&store).join("events_2026-12-01.jsonl"), lines.join("\n")).unwrap();
    (dir, store)
}

fn prices(store: &Store, text: &str) {
    fs::create_dir_all(store.base_dir().join("config")).unwrap();
    fs::write(prices::file(store), text).unwrap();
}

#[test]
fn days_are_the_calendars_also_where_the_clock_changes() {
    let of = |more: Value, at: &str| {
        let (start, end) = period(&asked(more), &now(at)).unwrap();
        (start.to_rfc3339(), end.to_rfc3339())
    };
    let long = of(json!({"since":"2026-10-25", "until":"2026-10-25"}), "2026-12-01T00:00:00Z");
    assert_eq!(long, ("2026-10-24T22:00:00+00:00".into(), "2026-10-25T23:00:00+00:00".into()), "25 hours");
    let short = of(json!({"since":"2026-3-29", "until":"2026-03-29"}), "2026-12-01T00:00:00Z");
    assert_eq!(short, ("2026-03-28T23:00:00+00:00".into(), "2026-03-29T22:00:00+00:00".into()), "23 hours");
    // The same time of the clock, and at least one day.
    assert_eq!(of(json!({"days":1}), "2026-10-25T12:00:00Z").0, "2026-10-24T11:00:00+00:00");
    assert_eq!(of(json!({"days":0}), "2026-12-02T12:00:00Z"), ("2026-12-01T12:00:00+00:00".into(), "2026-12-02T12:00:01+00:00".into()));
    assert_eq!(of(json!({"days":2, "until":"2026-12-10"}), "2026-12-24T00:00:00Z").0, "2026-12-08T23:00:00+00:00");
    assert!(of(json!({"days":i64::MAX}), "2026-12-24T00:00:00Z").0.starts_with('-'));
    for (more, name) in [(json!({"until":"10.12.2026"}), "until"), (json!({"since":"2026-02-30"}), "since")] {
        assert_eq!(period(&asked(more), &now("2026-12-01T00:00:00Z")), Err(format!("--{name} must be YYYY-MM-DD")));
    }
}

#[test]
fn a_report_names_what_was_paid_and_what_is_not_known() {
    let lines = [
        event("2026-12-01T10:00:00Z", "g-1-preview", json!({"operation":"transcribe", "note_file":"a.m4a", "audio_sec":"120.00", "tokens_in":"1000000",
            "tokens_audio":"600000", "tokens_out":"100000", "tokens_total":"1150000"})),
        event("2026-12-01T11:00:00Z", "g-1", json!({"operation":"card", "note_file":"a.m4a", "tokens_in":"2000", "tokens_out":"10"})),
        event("2026-12-01T12:00:00+0100", "other", json!({"tokens_in":"5"})),
        event("2026-12-01T12:00:00Z", "parakeet", json!({"operation":"transcribe", "engine":"on-device", "note_file":"b.m4a", "audio_sec":"90"})),
        event("2026-12-01T12:00:00Z", "g-1", json!({"operation":"card"})),
        json!({"v":1, "event_id":"e", "timestamp":"2026-12-01T12:00:00Z", "kind":"agent", "message":"m"}),
        {
            let mut failed = event("2026-12-01T12:00:00Z", "g-1", json!({"tokens_in":"9"}));
            failed["error"] = json!("503");
            failed
        },
        event("2026-10-01T12:00:00Z", "g-1", json!({"tokens_in":"9"})),
    ].map(|line| line.to_string());
    let (_dir, store) = library(&lines);
    prices(&store, r#"{"version":"v7","currency":"USD","models":{"g-1":{"input":1,"output":10,"audio_input":2}}}"#);
    let path = prices::file(&store).display().to_string();
    let text = report(&store, &asked(json!({})), &now("2026-12-02T12:00:00Z")).unwrap();
    let expected = "\
💸 WIMM cost report
   Calls:          4
   Notes touched:  2
   Tokens in/out:  1 002 005 / 100 010
   Thinking:       50 000 (billed as output) — 50 000 estimated as total − in − out on older records
   Audio tokens:   600 000
   Audio to cloud: 2.0 min
   On-device:      1.5 min (free)
   Cost:           $3.10  (1 call(s) had no price and are excluded)
   Per minute:     $1.55 / min sent to the cloud
   Per note:       $1.55

By operation:
  name                         calls   tok in       tok out    thinking     cost
  transcribe                   2       1 000 000    100 000    ~50 000      $3.10
  card                         1       2 000        10         —            $0.0021
  other                        1       5            0          —            $0.00
  ~ thinking partly estimated as total − in − out (records before tokens_thoughts)

Price table: version v7, 1 models — PATH
⚠️  No price for: other, parakeet
   Those calls are excluded from the totals above, not counted as free.";
    assert_eq!(text, expected.replace("PATH", &path));

    let rows = |group: &str| {
        let text = report(&store, &asked(json!({"group_by":group, "limit":1})), &now("2026-12-02T12:00:00Z")).unwrap();
        text.lines().skip_while(|line| !line.starts_with("By ")).nth(2).unwrap().split_whitespace().next().unwrap().to_string()
    };
    assert_eq!(["model", "day", "provider", "note"].map(rows), ["g-1-preview", "2026-12-01", "gemini", "a.m4a"]);
}

#[test]
fn a_day_is_the_users() {
    let late = event("2026-12-01T23:30:00Z", "m", json!({"tokens_in":"1"})).to_string();
    let (_dir, store) = library(&[late]);
    let text = |more: Value| report(&store, &asked(more), &now("2026-12-05T12:00:00Z")).unwrap();
    assert!(text(json!({"group_by":"day"})).contains("\n  2026-12-02 "));
    assert!(text(json!({"until":"2026-12-01"})).starts_with("No metered"));
    assert!(text(json!({"since":"2026-12-02", "until":"2026-12-02"})).starts_with("💸"));
}

#[test]
fn what_cannot_be_read_is_said() {
    let lines = ["{\"v\":1".to_string(), event("вчера", "m", json!({})).to_string(), event("2026-12-01T10:00:00Z", "m", json!({"n":1})).to_string(),
                 event("2026-12-01T10:00:00Z", "m", json!({})).to_string(), String::new()];
    let (_dir, store) = library(&lines);
    let text = |more: Value| report(&store, &asked(more), &now("2026-12-02T12:00:00Z"));
    let nothing = text(json!({})).unwrap();
    assert!(nothing.contains("\n1 LLM call(s) are logged for this period but carry no token counters —\n"), "{nothing}");
    assert!(nothing.ends_with("⚠️  3 line(s) of the event log cannot be read and are not counted."), "{nothing}");

    let (_dir, store) = library(&[event("2026-12-01T10:00:00Z", "m", json!({"tokens_in":"1"})).to_string()]);
    let text = |more: Value| report(&store, &asked(more), &now("2026-12-02T12:00:00Z"));
    assert!(text(json!({})).unwrap().contains("unknown — no price table (run"));
    prices(&store, "{\"version\":");
    let broken = text(json!({})).unwrap();
    assert!(broken.contains("unknown — the price table cannot be read") && broken.contains("Correct it by hand"), "{broken}");
    assert!(text(json!({"init_prices":true})).is_err());
    assert_eq!(fs::read_to_string(prices::file(&store)).unwrap(), "{\"version\":");
    fs::remove_file(prices::file(&store)).unwrap();
    assert!(text(json!({"init_prices":true})).unwrap().starts_with("Wrote price skeleton with 1 models to:\n"));
    assert!(text(json!({})).unwrap().contains("\n   Cost:           $0.00\n"));
}

#[test]
fn numbers_and_names_have_their_width() {
    assert_eq!([0, 999, 1_000, -12_345, 1_234_567].map(grouped), ["0", "999", "1 000", "-12 345", "1 234 567"]);
    assert_eq!([0.0, 0.0042, 0.01, 1.005].map(money), ["$0.00", "$0.0042", "$0.01", "$1.00"]);
    assert_eq!((padded("ёж", 3), padded("ёжики", 3)), ("ёж ".into(), "ёжи".into()));
}

#[test]
fn a_period_out_of_all_calendars_is_refused_or_ends_with_them() {
    let (_dir, store) = library(&[]);
    let now = now("2026-12-01T12:00:00Z");
    for wrong in ["+262142-12-31", "-262143-01-01", "0000-01-01", "+10000-01-01"] {
        assert_eq!(report(&store, &asked(json!({"since":wrong})), &now), Err("--since must be YYYY-MM-DD".into()), "{wrong}");
        assert_eq!(report(&store, &asked(json!({"until":wrong})), &now), Err("--until must be YYYY-MM-DD".into()), "{wrong}");
    }
    for fits in [json!({"until":"9999-12-31"}), json!({"since":"0001-01-01"}), json!({"days":i64::MAX}), json!({"days":95_000_000})] {
        assert!(report(&store, &asked(fits.clone()), &now).is_ok(), "{fits}");
    }
}

#[test]
fn no_days_and_less_are_one_day() {
    let of = |days: i64| period(&asked(json!({"days":days})), &now("2026-12-01T12:00:00Z")).unwrap();
    assert_eq!((of(0), of(-5)), (of(1), of(1)));
}
