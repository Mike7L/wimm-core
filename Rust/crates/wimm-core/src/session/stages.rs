//! How long the stages of one command took: in its answer, and in a file of its own beside the session.
use std::collections::BTreeMap;
use std::fs;
use std::time::{Duration, Instant};

use chrono::Utc;
use serde_json::{json, Value};

use crate::identity::iso8601;
use crate::registry_edit::pretty;
use crate::sidecar::write_atomically;
use crate::Store;

pub(crate) struct Stages {
    operation: String,
    started: Instant,
    last: Instant,
    /// Milliseconds.
    times: BTreeMap<&'static str, f64>,
    counts: BTreeMap<&'static str, usize>,
    outcome: &'static str,
    /// What the answer says of the times. The file says the same.
    told: Option<Value>,
}

impl Stages {
    pub(crate) fn new(operation: impl Into<String>) -> Stages {
        let now = Instant::now();
        let (times, counts) = (BTreeMap::new(), BTreeMap::new());
        Stages { operation: operation.into(), started: now, last: now, times, counts, outcome: "failed", told: None }
    }

    /// The time since the last mark was the stage `name`.
    pub(crate) fn mark(&mut self, name: &'static str) {
        *self.times.entry(name).or_default() += self.last.elapsed().as_secs_f64() * 1e3;
        self.last = Instant::now();
    }

    pub(crate) fn age(&self) -> Duration {
        self.started.elapsed()
    }

    pub(super) fn count(&mut self, name: &'static str, more: usize) {
        *self.counts.entry(name).or_default() += more;
    }

    /// The answer with its times.
    pub(super) fn finish(&mut self, mut answer: Value) -> Value {
        self.mark("report");
        let has_findings = answer["findings"].as_array().is_some_and(|findings| !findings.is_empty());
        self.outcome = if has_findings { "findings" } else { "succeeded" };
        answer["work_counts"] = json!(self.counts);
        self.close(answer, None)
    }

    /// After `stage`, which came when the answer was made already.
    pub(super) fn close(&mut self, mut answer: Value, stage: Option<&'static str>) -> Value {
        if let Some(stage) = stage {
            self.mark(stage);
        }
        let times = self.so_far();
        answer["timings_ms"] = times.clone();
        self.told = Some(times);
        answer
    }

    pub(super) fn replayed(&mut self) {
        self.outcome = "replayed";
        self.mark("replay");
    }

    pub(crate) fn so_far(&self) -> Value {
        let mut times = json!(self.times);
        times["total"] = json!(self.started.elapsed().as_secs_f64() * 1e3);
        times
    }

    /// Only for whoever looks into the speed, so a failure is nobody's concern.
    pub(super) fn write(&self, store: &Store, run: &str) {
        let Ok(session) = super::file(store, run) else { return };
        let folder = session.with_extension("timings");
        let about = json!({
            "operation":self.operation, "outcome":self.outcome, "recorded_at":iso8601(Utc::now()), "work_counts":self.counts,
            "timings_ms":self.told.clone().unwrap_or_else(|| self.so_far()),
        });
        let _ = fs::create_dir_all(&folder);
        let _ = write_atomically(&folder.join(format!("{}.json", super::unique())), pretty(&about, 0).as_bytes(), None);
    }
}
