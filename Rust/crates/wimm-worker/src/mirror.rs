//! `wimm-worker mirror`: one delivery pass between the Mac library and one
//! mirror (`wimm_core::mirror`). Studio writes the request on stdin and reads
//! one JSON report from stdout; the process ends with the pass.
use anyhow::{ensure, Context, Result};
use serde::Deserialize;
use std::{
    io::{self, Read, Write},
    path::PathBuf,
};
use wimm_core::{mirror, Store};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    library: PathBuf,
    /// `<rclone remote>:<folder>`, as in `WIMM_SYNC_DEST` with or without `rclone:`.
    remote: String,
    document: Option<PathBuf>,
}

pub(crate) fn run() -> Result<()> {
    let mut input = Vec::new();
    io::stdin().lock().take(64 * 1024).read_to_end(&mut input)?;
    let request: Request = serde_json::from_slice(&input).context("mirror request")?;
    let remote = request.remote.strip_prefix("rclone:").unwrap_or(&request.remote).to_owned();
    ensure!(!remote.is_empty() && !remote.starts_with('-'), "invalid remote");
    ensure!(request.library.is_absolute() && request.library.join("Recordings").is_dir(), "invalid library");
    ensure!(request.document.as_ref().is_none_or(|d| d.is_absolute()), "invalid document");
    let report = match mirror::find_rclone() {
        Some(rclone) => {
            let target = mirror::Target { remote, document: request.document };
            mirror::run(&Store::at(&request.library), &target, &rclone)
        }
        None => mirror::Report {
            errors: vec!["rclone не найден (/opt/homebrew/bin, /usr/local/bin)".into()],
            ..Default::default()
        },
    };
    let mut out = io::stdout().lock();
    serde_json::to_writer(&mut out, &report)?;
    out.write_all(b"\n")?;
    out.flush()?;
    Ok(())
}
