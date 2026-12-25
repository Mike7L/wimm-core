//! A file session's packet answered by a model instead of an agent with files: asked once, and once more with the
//! sections that the first answer could not reach.
use std::fs::DirBuilder;
use std::os::unix::fs::DirBuilderExt;
use std::path::Path;
use std::time::Instant;

use chrono::{DateTime, FixedOffset, TimeDelta};
use serde::Deserialize;
use serde_json::{json, Value};
use uuid::Uuid;

use super::{stopped, write, Asker, Execution, Executor, Model, Question, Total, CODEX_SCHEMA};
use crate::registry_edit::pretty;
use crate::session::{apply, more, prompt, Apply, Asked, Prompted};
use crate::Store;

const SYSTEM: &str = include_str!("session_system.txt");
/// For one answer of a program.
const SECONDS: u64 = 600;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Session {
    pub(super) run: String,
    /// `false`: only what would be sent.
    pub(super) send: bool,
    /// Otherwise the answer is only checked.
    pub(super) commit: bool,
    pub(super) model: Model,
}

/// Returns the report for the caller, and the run's record when a pass was made.
pub fn session(store: &Store, asked: &Session, now: DateTime<FixedOffset>, asker: &mut dyn Asker) -> Result<Value, String> {
    let (began, model, executor) = (Instant::now(), &asked.model, asked.model.executor);
    model.check()?;
    let (mut packet, lock) = prompt(store, &asked.run, asked.send, asked.commit)?;
    let mut report = json!({
        "run_id":asked.run, "response_format":2, "model":model.model, "effort":model.effort, "order":"notes-first",
        "prompt_bytes":packet.text.len(), "document_read_bytes":packet.document_read_bytes, "source_count":packet.source_count,
        "sent":asked.send,
    });
    if !asked.send {
        return Ok(json!({"report":pretty(&report, 0)}));
    }
    let (prices, mut total) = (model.prices(store), Total::new());
    let room = |packet: &Prompted, total: &Total| {
        let left = total.left(model)?;
        prices.refusal(packet.text.len() + SYSTEM.trim_end().len(), executor, model.model.as_deref(), left).map_or(Ok(()), Err)
    };
    room(&packet, &total)?;

    let folder = packet.folder.join(format!("{}-{}", executor.name(), Uuid::new_v4().hyphenated().to_string().to_uppercase()));
    let make = |folder: &Path| {
        DirBuilder::new().mode(0o700).create(folder).map_err(|error| format!("{} could not be made ({error}).", folder.display()))
    };
    let ask = |asker: &mut dyn Asker, folder: &Path, prompt: &str, total: &mut Total| -> Result<Execution, String> {
        make(folder)?;
        let question = Question {
            folder, record: "execution.json", system: SYSTEM.trim_end(), prompt, earlier: None,
            schema: (executor == Executor::Codex).then_some(CODEX_SCHEMA), seconds: SECONDS,
        };
        let execution = asker.ask(model.attempt(&question, &prices)?);
        total.add(&execution);
        execution.save(&folder.join(question.record))?;
        Ok(execution)
    };
    // Of all requests together.
    let record = folder.join("execution.json");
    let mut execution = ask(asker, &folder, &packet.text, &mut total)?;
    let failed = || format!("The secretary did not return a successful response. See {}", record.display());
    let mut answer = execution.answer().ok_or_else(failed)?;
    let mut requests = 1;
    let next = more(store, &asked.run, &lock, &packet, &answer, false, now).ok().flatten();
    if let Some(next) = next.filter(|next| stopped(asker).is_none() && room(next, &total).is_ok()) {
        write(&folder.join("response-1.json"), &answer)?;
        let second = ask(asker, &folder.join("round-2"), &next.text, &mut total);
        requests = 2;
        // Without a second answer the first, which is paid, still says what it says.
        if let Some((second, text)) = second.ok().and_then(|second| Some((second.clone(), second.answer()?))) {
            if let Ok(Some(kept)) = more(store, &asked.run, &lock, &packet, &answer, true, now) {
                (packet, execution, answer) = (kept, second, text);
            }
        }
        total.with(&execution).save(&record)?;
    }
    let response = folder.join("response.json");
    write(&response, &answer)?;
    if let Some(reason) = stopped(asker) {
        return Err(format!("{reason} The paid response is saved at {}.", response.display()));
    }

    // The answer is applied under a lock of its own, and only to this packet.
    drop(lock);
    let model = Asked { input_sha256: packet.input_sha256, execution: total.with(&execution) };
    let asked = Apply { run: asked.run.clone(), response: answer, dry_run: !asked.commit, asked: Some(model) };
    let applied = apply(store, &asked, now + TimeDelta::from_std(began.elapsed()).unwrap_or_default())
        .map_err(|reason| format!("Secretary response saved at {}. Processing failed: {reason}", response.display()))?;
    write(&folder.join("validation.json"), &applied.report)?;
    for (name, value) in [
        ("response", json!(response)), ("execution", json!(record)), ("requests", json!(requests)),
        ("document_read_bytes", json!(packet.document_read_bytes)), ("validation", serde_json::from_str(&applied.report).unwrap_or_default()),
    ] {
        report[name] = value;
    }
    Ok(json!({"report":pretty(&report, 0), "record":applied.record}))
}
