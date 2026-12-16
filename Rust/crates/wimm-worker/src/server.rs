use crate::agy::Run;
use crate::journal::{Job, Journal, State};
use anyhow::{ensure, Context, Result};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    fs,
    io::{self, BufRead, Read, Write},
    path::PathBuf,
    sync::mpsc::{self, RecvTimeoutError},
    thread,
    time::Duration,
};

pub(crate) enum Message {
    Command(Command),
    Disconnect,
    Output(String, Vec<u8>),
    Eof(String),
    Broken(String),
}
#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub(crate) enum Command {
    Enqueue { job: Job },
    Execution { record: Value },
    Permit { id: String },
    Cancel { id: String },
    Remove { id: String },
    Pause,
    Resume,
    Suspend,
}

pub(crate) fn read_line(r: &mut impl BufRead, limit: u64) -> Result<Option<Vec<u8>>> {
    let mut bytes = Vec::new();
    let n = r.take(limit + 1).read_until(b'\n', &mut bytes)?;
    ensure!(n as u64 <= limit, "oversized frame");
    Ok((n > 0).then_some(bytes))
}
fn emit(value: Value) -> Result<()> {
    let mut out = io::stdout().lock();
    serde_json::to_writer(&mut out, &value)?;
    out.write_all(b"\n")?;
    out.flush()?;
    Ok(())
}
fn changed(job: &Job) -> Result<()> {
    emit(json!({"event":"job","job":job}))
}

pub(crate) fn run() -> Result<()> {
    let mut args = std::env::args_os().skip(1);
    let path = PathBuf::from(args.next().context("missing journal")?);
    ensure!(
        path.is_absolute() && path.extension().is_some_and(|e| e == "sqlite3"),
        "invalid journal"
    );
    let binary = match args.next() {
        Some(flag) => {
            ensure!(flag == "--synthetic", "unsupported option");
            PathBuf::from(args.next().context("missing fixture")?)
        }
        None => {
            ensure!(
                std::env::var_os("WIMM_TEST_MODE").is_none(),
                "fixture required"
            );
            let home = PathBuf::from(std::env::var_os("HOME").context("home")?);
            [
                home.join(".local/bin/agy"),
                "/opt/homebrew/bin/agy".into(),
                "/usr/local/bin/agy".into(),
            ]
            .into_iter()
            .find(|p| p.is_file())
            .unwrap_or_default()
        }
    };
    ensure!(args.next().is_none(), "unexpected arguments");
    unsafe {
        libc::umask(0o077);
    }
    fs::create_dir_all(path.parent().context("journal parent")?)?;
    let db = Journal::open(&path)?;
    for job in db.list()? {
        emit(json!({"event":"history","job":job}))?;
    }
    for record in db.executions()? {
        emit(json!({"event":"execution_history","record":record}))?;
    }
    emit(json!({"event":"ready","version":1}))?;
    let (tx, rx) = mpsc::sync_channel(8);
    let input = tx.clone();
    thread::spawn(move || {
        let mut stdin = io::stdin().lock();
        while let Ok(Some(line)) = read_line(&mut stdin, 640 * 1024) {
            let Ok(command) = serde_json::from_slice::<Command>(&line) else {
                break;
            };
            if input.send(Message::Command(command)).is_err() {
                return;
            }
        }
        let _ = input.send(Message::Disconnect);
    });
    let mut running: Option<Run> = None;
    let mut offered: Option<String> = None;
    let mut paused = db.next()?.is_some();
    loop {
        let message = if running.is_some() {
            rx.recv_timeout(Duration::from_millis(100))
        } else {
            rx.recv().map_err(|_| RecvTimeoutError::Disconnected)
        };
        let active = running.as_ref().map(|r| r.id.clone());
        let mut broken = false;
        match message {
            Ok(Message::Disconnect) | Err(RecvTimeoutError::Disconnected) => break,
            Ok(Message::Command(c)) => match c {
                Command::Execution { record } => {
                    if db.put_execution(&record).is_ok() {
                        emit(json!({"event":"execution","record":record}))?;
                    } else {
                        emit(json!({"event":"execution_error"}))?;
                    }
                }
                Command::Enqueue { job } => {
                    let empty = running.is_none() && db.next()?.is_none();
                    if db.enqueue(&job)? {
                        if empty {
                            paused = false;
                        }
                        changed(&job)?;
                    } else {
                        emit(json!({"event":"duplicate","job":db.get(&job.id)?}))?;
                    }
                }
                Command::Resume if running.is_none() => {
                    paused = false;
                }
                Command::Pause => {
                    paused = true;
                    offered = None;
                }
                Command::Permit { id }
                    if !paused && running.is_none() && offered.as_ref() == Some(&id) =>
                {
                    offered = None;
                    if let Some(job) = db.claim(&id)? {
                        changed(&job)?;
                        if !binary.is_file() {
                            changed(&db.stop(
                                &id,
                                State::Failed,
                                "Не найден исполняемый файл agy.",
                            )?)?;
                            paused = true;
                        } else {
                            match Run::launch(&job, &binary, tx.clone()) {
                                Ok(run) => running = Some(run),
                                Err(_) => {
                                    changed(&db.stop(
                                        &id,
                                        State::Interrupted,
                                        "Запуск не подтверждён. Проверь сессию.",
                                    )?)?;
                                    paused = true;
                                }
                            }
                        }
                    }
                }
                Command::Remove { id }
                    if db.get(&id)?.is_some_and(|j| j.state == State::Queued) =>
                {
                    if offered.as_ref() == Some(&id) {
                        offered = None;
                    }
                    changed(&db.stop(&id, State::Cancelled, "Снято с очереди до запуска.")?)?;
                }
                Command::Suspend | Command::Cancel { .. } => {
                    if matches!(&c,Command::Cancel{id} if active.as_ref()!=Some(id)) {
                        continue;
                    }
                    paused = true;
                    offered = None;
                    if let Some(run) = running.take() {
                        let id = run.id.clone();
                        drop(run);
                        changed(&db.stop(
                            &id,
                            State::Cancelled,
                            "Остановлено. Проверь уже внесённые изменения.",
                        )?)?;
                    }
                }
                _ => {}
            },
            Ok(Message::Output(id, line)) if active.as_ref() == Some(&id) => {
                match running.as_mut().unwrap().event(&line) {
                    Ok(Some(session)) => {
                        let job = db.get(&id)?.context("missing run")?;
                        if job.conversation.as_ref().is_some_and(|s| s != &session)
                            || job.resume.as_ref().is_some_and(|s| s != &session)
                        {
                            broken = true
                        } else if job.conversation.is_none() {
                            changed(&db.bind(&id, &session)?)?;
                        }
                    }
                    Err(_) => broken = true,
                    _ => {}
                }
            }
            Ok(Message::Eof(id)) if active.as_ref() == Some(&id) => {
                running.as_mut().unwrap().eof = true
            }
            Ok(Message::Broken(id)) if active.as_ref() == Some(&id) => broken = true,
            _ => {}
        }
        if let Some(run) = running.as_mut() {
            let id = run.id.clone();
            match (broken, run.finished()) {
                (true, _) | (_, Err(_)) => {
                    running = None;
                    paused = true;
                    changed(&db.stop(
                        &id,
                        State::Interrupted,
                        "Результат неизвестен. Проверь сессию перед новой попыткой.",
                    )?)?;
                }
                (false, Ok(true)) => {
                    let (session, text) = run.result.take().context("missing result")?;
                    let received = db.receive(&id, &session, &text)?;
                    running = None;
                    changed(&db.acknowledge(received)?)?;
                }
                _ => {}
            }
        }
        if !paused && running.is_none() && offered.is_none() {
            if let Some(job) = db.next()? {
                offered = Some(job.id.clone());
                emit(json!({"event":"offer","job":job}))?;
            } else {
                emit(json!({"event":"idle"}))?;
            }
        }
    }
    Ok(())
}
