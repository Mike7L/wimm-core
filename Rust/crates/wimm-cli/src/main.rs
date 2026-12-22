//! `wimm` — the Rust command line for the Wimm note library: record and
//! transcribe, read and search notes, serve them to an agent over MCP, open the HUD.

#[cfg(any(target_os = "macos", windows))]
use std::io::{IsTerminal, Write};
use std::io::{self, Read};
use std::path::PathBuf;
#[cfg(any(target_os = "macos", windows))]
use std::sync::atomic::{AtomicBool, Ordering};
#[cfg(any(target_os = "macos", windows))]
use std::sync::Arc;
#[cfg(any(target_os = "macos", unix, windows))]
use std::time::Duration;
#[cfg(any(target_os = "macos", windows))]
use std::time::Instant;

use anyhow::{bail, Context, Result};
use chrono::Local;
use clap::{Args, Parser, Subcommand};
use wimm_core::recall::{self, Window};
#[cfg(any(target_os = "macos", windows))]
use wimm_core::store::BASE_DIR_ENV;
#[cfg(target_os = "macos")]
use wimm_core::audio;
#[cfg(any(target_os = "macos", windows))]
use wimm_core::{recorder, transcribe, LiveMode, RecordFormat, Recorder};
use wimm_core::{evidence, marks, outbox, mcp::McpServer, privacy, trash, Library, NoteKind, Store};

#[derive(Parser)]
#[command(name = "wimm", version, about = "Wimm in Rust: record voice notes, read and search the library, serve it over MCP")]
struct Cli {
    /// Library directory (default: $WIMM_BASE_DIR, else ~/Library/Application Support/WimmRust)
    #[arg(long, global = true, value_name = "DIR")]
    library: Option<PathBuf>,

    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Record from the microphone into a new note (AAC 96 kbps, or Opus 24 kbps
    /// with --format opus), with live text while recording and a Parakeet run
    /// over the file afterwards. Windows records Opus only, without text; in a
    /// mirror the note is queued in the Outbox for the Mac
    #[cfg(any(target_os = "macos", windows))]
    Record(RecordArgs),
    /// Run Parakeet (on-device) over a recording: id, id prefix or file name
    #[cfg(target_os = "macos")]
    Transcribe {
        note: String,
    },
    /// List microphones
    #[cfg(any(target_os = "macos", windows))]
    Devices,
    /// Read, search and create notes
    #[command(subcommand)]
    Notes(NotesCommand),
    /// Serve the note library to an AI agent over MCP (stdio)
    Mcp {
        /// Serve only synthetic test tasks for this process, without library tools
        #[arg(long)]
        task_probe: bool,
        /// Only say whether the tools that WIMM_MCP_TOOLS names can be served from this library
        #[arg(long, conflicts_with = "task_probe")]
        check: bool,
    },
    /// Open the recording HUD
    #[cfg(any(target_os = "macos", windows))]
    Hud {
        /// Start recording at launch
        #[arg(long)]
        record: bool,
        /// Attach the pill to the middle of this screen edge: top, bottom, left or right
        #[arg(long, value_parser = ["top", "bottom", "left", "right"])]
        edge: Option<String>,
        /// A free floating panel instead of the pill on a screen edge
        #[arg(long)]
        no_island: bool,
        /// Audio format: aac or opus (saved as the HUD preference)
        #[arg(long, value_enum)]
        format: Option<CliRecordFormat>,
    },
    /// Hidden developer utilities
    #[cfg(target_os = "macos")]
    #[command(hide = true, subcommand)]
    Dev(DevCommand),
    /// Show which library is in use and what it holds
    Info,
}

#[cfg(any(target_os = "macos", windows))]
#[derive(clap::ValueEnum, Clone, Copy)]
enum CliRecordFormat {
    Aac,
    Opus,
}

#[cfg(any(target_os = "macos", windows))]
impl From<CliRecordFormat> for RecordFormat {
    fn from(value: CliRecordFormat) -> Self {
        match value {
            CliRecordFormat::Aac => RecordFormat::Aac,
            CliRecordFormat::Opus => RecordFormat::Opus,
        }
    }
}

#[cfg(target_os = "macos")]
#[derive(Subcommand)]
enum DevCommand {
    /// Encode any AudioToolbox-readable audio file to 24 kbps mono Ogg Opus
    OpusEncode {
        input: PathBuf,
        output: PathBuf,
    },
}

#[cfg(any(target_os = "macos", windows))]
#[derive(Args)]
struct RecordArgs {
    /// Microphone name, or a part of it (default: the system input)
    #[arg(long, short)]
    device: Option<String>,
    /// Stop after this many seconds (default: until Enter or Ctrl-C)
    #[arg(long, short, value_name = "N")]
    seconds: Option<f64>,
    /// Audio format: aac (default, 96 kbps) or opus (24 kbps mono); falls back to $WIMM_RECORD_FORMAT
    #[arg(long, value_enum)]
    format: Option<CliRecordFormat>,
    /// No level meter
    #[arg(long, short)]
    quiet: bool,
    /// No live text while recording
    #[arg(long)]
    no_live: bool,
    /// No Parakeet run over the file after recording
    #[arg(long)]
    no_transcribe: bool,
}

#[derive(Subcommand)]
enum NotesCommand {
    /// Import queued JSON files and print acknowledged filenames, one per line
    #[cfg(target_os = "macos")]
    ImportOutbox {
        #[arg(long)]
        dir: PathBuf,
    },
    /// List pending deliveries
    Outbox,
    /// Move notes to Wimm's Trash through Studio, only at the user's own request
    /// (dry run unless --apply). This command never moves a library file:
    /// it leaves a request that Studio carries out with its own delete.
    Trash(TrashArgs),
    /// Mirror pull: take fetched trash requests and cancels into this library's
    /// queue and print the acknowledged file names, one per line
    #[cfg(target_os = "macos")]
    ImportTrashRequests {
        #[arg(long)]
        dir: PathBuf,
    },
    /// Newest notes first
    Recent {
        /// Only the last N days
        #[arg(long)]
        days: Option<i64>,
        #[command(flatten)]
        window: WindowArgs,
        /// Hide silent, failed and textless recordings
        #[arg(long)]
        hide_empty: bool,
        #[arg(long, default_value_t = 20)]
        limit: usize,
        #[arg(long, default_value_t = 0)]
        offset: usize,
    },
    /// Full-text search: every word must occur, word endings are ignored
    Search {
        #[arg(required = true)]
        query: Vec<String>,
        #[command(flatten)]
        window: WindowArgs,
        #[arg(long, default_value_t = 10)]
        limit: usize,
        #[arg(long, default_value_t = 0)]
        offset: usize,
    },
    /// Read one note: id, id prefix or file name
    Get {
        note: String,
        /// Do not cut long text
        #[arg(long)]
        full: bool,
    },
    /// Save Markdown as a new note (from --file, else stdin)
    Create {
        #[arg(long)]
        title: String,
        #[arg(long, value_name = "PATH")]
        file: Option<PathBuf>,
    },
}

#[derive(Args)]
struct TrashArgs {
    /// Note file names in Recordings (e.g. Wimm_2026-11-15_03-14-11_B98F1BC3.aac)
    names: Vec<String>,
    /// Queue the request for Studio. Without it nothing is written.
    #[arg(long, conflicts_with_all = ["pending", "cancel"])]
    apply: bool,
    /// List requests that still wait, and Studio's latest receipts
    #[arg(long, conflicts_with_all = ["apply", "cancel", "names"])]
    pending: bool,
    /// Cancel a waiting request by its id
    #[arg(long, value_name = "ID", conflicts_with_all = ["apply", "pending", "names"])]
    cancel: Option<String>,
    /// Seconds to wait for Studio's receipt after --apply on the Mac
    #[arg(long, default_value_t = 15)]
    wait: u64,
}

#[derive(Args)]
struct WindowArgs {
    /// Recorded on/after (YYYY-MM-DD, YYYY-MM-DDTHH:MM[:SS], or ISO 8601)
    #[arg(long)]
    since: Option<String>,
    /// Recorded before
    #[arg(long)]
    until: Option<String>,
    /// File or metadata changed on/after
    #[arg(long)]
    updated_since: Option<String>,
}

impl WindowArgs {
    fn window(&self) -> Result<Window> {
        let parse = |name: &str, raw: &Option<String>| {
            raw.as_deref()
                .map(|raw| recall::parse_date(raw).map_err(|error| anyhow::anyhow!("--{name}: {error}")))
                .transpose()
        };
        Ok(Window {
            since: parse("since", &self.since)?,
            until: parse("until", &self.until)?,
            updated_since: parse("updated-since", &self.updated_since)?,
        })
    }
}

fn main() {
    let cli = Cli::parse();
    if let Err(error) = run(cli) {
        eprintln!("wimm: {error:#}");
        std::process::exit(1);
    }
}

fn run(cli: Cli) -> Result<()> {
    let store = match &cli.library {
        Some(path) => Store::at(path),
        None => Store::from_env(),
    };
    match cli.command {
        #[cfg(any(target_os = "macos", windows))]
        Command::Record(args) => record(&store, args),
        #[cfg(target_os = "macos")]
        Command::Transcribe { note } => transcribe_note(&store, &note),
        #[cfg(any(target_os = "macos", windows))]
        Command::Devices => devices(),
        Command::Notes(command) => notes(&store, command),
        Command::Mcp { check: true, .. } => check_mcp(store),
        Command::Mcp { task_probe, .. } => serve_mcp(store, task_probe),
        #[cfg(any(target_os = "macos", windows))]
        Command::Hud { record, edge, no_island, format } => open_hud(&store, record, edge, no_island, format),
        #[cfg(target_os = "macos")]
        Command::Dev(DevCommand::OpusEncode { input, output }) => audio::encode_file_to_opus(&input, &output),
        Command::Info => info(store),
    }
}

// MARK: - record

#[cfg(any(target_os = "macos", windows))]
fn record(store: &Store, args: RecordArgs) -> Result<()> {
    if args.seconds.is_some_and(|seconds| !(seconds > 0.0)) {
        bail!("--seconds must be positive");
    }
    let stop = Arc::new(AtomicBool::new(false));
    {
        let stop = stop.clone();
        ctrlc::set_handler(move || stop.store(true, Ordering::SeqCst)).context("installing the Ctrl-C handler")?;
    }
    let interactive = io::stdin().is_terminal();
    if interactive {
        // Enter stops too. Without a terminal stdin may be closed, which would
        // read as an immediate Enter.
        let stop = stop.clone();
        std::thread::spawn(move || {
            let mut line = String::new();
            let _ = io::stdin().read_line(&mut line);
            stop.store(true, Ordering::SeqCst);
        });
    } else if args.seconds.is_none() {
        eprintln!("wimm: no terminal on stdin — stop with Ctrl-C (SIGINT) or pass --seconds");
    }

    let live = if !args.no_live && transcribe::live_wanted() { LiveMode::On } else { LiveMode::Off };
    let format = args.format.map(Into::into).unwrap_or_else(RecordFormat::from_env);
    let recording = Recorder::start_with_format(store, args.device.as_deref(), live, format)?;
    let meter = !args.quiet && io::stderr().is_terminal();
    eprintln!("Recording from «{}» → {}", recording.device_name(), recording.path().display());
    if recording.live_text().is_some() {
        eprintln!("Live text is on (Parakeet); it starts once the model is loaded.");
    }
    eprintln!(
        "{}",
        match (args.seconds, interactive) {
            (Some(seconds), _) => format!("Stops after {seconds} s (or Ctrl-C)."),
            (None, true) => "Press Enter or Ctrl-C to stop.".to_string(),
            (None, false) => "Send SIGINT to stop.".to_string(),
        }
    );

    let started = Instant::now();
    let mut device_error = None;
    while !stop.load(Ordering::SeqCst) {
        if args.seconds.is_some_and(|seconds| recording.elapsed().as_secs_f64() >= seconds) {
            break;
        }
        // A microphone that delivers nothing would otherwise never reach --seconds.
        if args.seconds.is_some_and(|seconds| started.elapsed().as_secs_f64() >= seconds + 5.0) {
            break;
        }
        if let Some(error) = recording.stream_error() {
            device_error = Some(error);
            break;
        }
        if meter {
            let seconds = recording.elapsed().as_secs();
            let filled = (recording.level() * 20.0).round() as usize;
            // The last words heard follow the meter; `ESC[K` clears what a longer line left.
            let heard = recording.live_text().map(|text| tail(&text, 44)).unwrap_or_default();
            eprint!(
                "\r● {:02}:{:02}  {}{}  {heard}\x1b[K",
                seconds / 60,
                seconds % 60,
                "▮".repeat(filled),
                "▯".repeat(20 - filled)
            );
            let _ = io::stderr().flush();
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    if meter {
        eprintln!();
    }
    if let Some(error) = device_error {
        eprintln!("wimm: the microphone stopped: {error}");
    }

    let finished = recording.stop()?;
    eprintln!(
        "Saved {:.1} s, {} KB from «{}». Note id: {}",
        finished.duration_seconds,
        finished.bytes.div_ceil(1024),
        finished.device_name,
        finished.note_id
    );
    if finished.queued {
        eprintln!("Queued in the Outbox: the Mac imports it at its next mirror sync.");
    }
    if finished.silent {
        eprintln!(
            "wimm: warning: the microphone delivered only silence. Check the system's microphone privacy \
             setting for the app this command runs in."
        );
    }
    match finished.live_text.as_deref() {
        Some("") => eprintln!("Live text: nothing was heard."),
        Some(text) => eprintln!("Live text: {text}"),
        None => {}
    }
    if !args.no_transcribe && !finished.silent && transcribe::swift_cli().is_some() {
        eprintln!("Parakeet reads the file…");
        // The note is saved either way; a failed run can be repeated with `wimm transcribe`.
        match transcribe::parakeet_file_run(store, &finished.path) {
            Ok(summary) => eprintln!("{summary}"),
            Err(error) => eprintln!("wimm: {error:#}"),
        }
    }
    println!("{}", finished.path.display());
    Ok(())
}

/// The end of `text` on one line, at most `width` characters.
#[cfg(any(target_os = "macos", windows))]
fn tail(text: &str, width: usize) -> String {
    let line: Vec<char> = text.chars().map(|c| if c.is_whitespace() { ' ' } else { c }).collect();
    if line.len() <= width {
        return line.into_iter().collect();
    }
    std::iter::once('…').chain(line[line.len() - (width - 1)..].iter().copied()).collect()
}

#[cfg(target_os = "macos")]
fn transcribe_note(store: &Store, reference: &str) -> Result<()> {
    let mut library = Library::new(store.clone());
    let (path, id) = {
        let note = recall::resolve(library.refresh()?, reference).map_err(anyhow::Error::msg)?;
        if note.kind != NoteKind::Audio {
            bail!("[{}] is not audio ({}) — nothing to transcribe", note.id, note.kind.as_str());
        }
        (note.path.clone(), note.id.clone())
    };
    eprintln!("Parakeet reads {}…", path.file_name().map(|n| n.to_string_lossy()).unwrap_or_default());
    eprintln!("{}", transcribe::parakeet_file_run(store, &path)?);
    let notes = library.refresh()?;
    let note = recall::resolve(notes, &id).map_err(anyhow::Error::msg)?;
    println!("{}", evidence::read_note(note, true, marks::note_lines(store, note)));
    Ok(())
}

#[cfg(any(target_os = "macos", windows))]
fn devices() -> Result<()> {
    let devices = recorder::input_devices()?;
    if devices.is_empty() {
        println!("No input devices.");
    }
    for device in devices {
        println!("{} {}  ({})", if device.is_default { "*" } else { " " }, device.name, device.transport);
    }
    Ok(())
}

// MARK: - notes

fn notes(store: &Store, command: NotesCommand) -> Result<()> {
    let mut library = Library::new(store.clone());
    match command {
        NotesCommand::Recent { days, window, hide_empty, limit, offset } => {
            let mut window = window.window()?;
            let cutoff = days.filter(|days| *days > 0).and_then(|days| recall::days_before(Local::now(), days));
            if let Some(cutoff) = cutoff {
                window.since = Some(window.since.map_or(cutoff, |since| since.max(cutoff)));
            }
            let page = recall::recent(library.refresh()?, &window, !hide_empty, offset, limit);
            println!("{}", recall::render_recent(&page, offset));
        }
        NotesCommand::Search { query, window, limit, offset } => {
            let query = query.join(" ");
            let page = recall::search(library.refresh()?, &query, &window.window()?, offset, limit);
            println!("{}", recall::render_search(&page, &query, offset));
        }
        NotesCommand::Get { note, full } => {
            let notes = library.refresh()?;
            let note = recall::resolve(notes, &note).map_err(anyhow::Error::msg)?;
            println!("{}", evidence::read_note(note, full, marks::note_lines(store, note)));
        }
        #[cfg(target_os = "macos")]
        NotesCommand::ImportOutbox { dir } => {
            for name in outbox::import(store, &dir)? {
                println!("{name}");
            }
        }
        NotesCommand::Outbox => {
            for note in outbox::pending(store)? {
                println!("{}  {}  {}", note.id, note.date, note.title.unwrap_or_default());
            }
        }
        NotesCommand::Trash(args) => return trash_notes(store, args),
        #[cfg(target_os = "macos")]
        NotesCommand::ImportTrashRequests { dir } => {
            let ack = trash::import(store, &dir)?;
            if !ack.is_empty() {
                trash::wake_studio();
            }
            for name in ack {
                println!("{name}");
            }
        }
        NotesCommand::Create { title, file } => {
            let body = match file {
                Some(path) => {
                    std::fs::read_to_string(&path).with_context(|| format!("reading {}", path.display()))?
                }
                None => {
                    let mut body = String::new();
                    io::stdin().read_to_string(&mut body).context("reading Markdown from stdin")?;
                    body
                }
            };
            let saved = outbox::create(store, &title, &body, "cli", Local::now())?;
            eprintln!("{} id: {}", if saved.queued { "Queued note" } else { "Note" }, saved.id);
            println!("{}", saved.path.display());
        }
    }
    Ok(())
}

// MARK: - trash

fn trash_notes(store: &Store, args: TrashArgs) -> Result<()> {
    if args.pending {
        return trash_pending(store);
    }
    if let Some(id) = args.cancel {
        let outcome = trash::cancel(store, &id)?;
        match outcome {
            trash::CancelOutcome::Cancelled => println!("Cancelled {id}: it will not run."),
            trash::CancelOutcome::AlreadyCancelled => println!("{id} was already cancelled."),
            trash::CancelOutcome::CancelSent => println!(
                "{id} has already left for the Mac; the cancel follows it with the next mirror sync. \
                 It wins unless Studio takes the request first: check `wimm notes trash --pending`."
            ),
            trash::CancelOutcome::TooLate => {
                println!("Too late: Studio has already taken or finished {id}. Restore notes from Wimm's Trash.");
                std::process::exit(1);
            }
        }
        return Ok(());
    }

    let plan = trash::plan(store, &args.names);
    let mirror = trash::is_mirror(store)?;
    println!(
        "{} on {}{}",
        if args.apply { "APPLY" } else { "DRY RUN (nothing changed)" },
        store.base_dir().display(),
        if mirror { " (mirror: the Mac's Studio does the move)" } else { "" }
    );
    println!("Notes to move to Wimm's Trash: {}", plan.notes.len());
    for note in &plan.notes {
        let date = note.date.map(|d| d.format("%Y-%m-%d %H:%M").to_string()).unwrap_or_else(|| "-".into());
        println!("  {}  {}  {}", note.name, note.kind.as_str(), date);
    }
    for (name, reason) in &plan.rejected {
        println!("Rejected {name}: {}", reason.text());
    }
    if plan.notes.len() > trash::MAX_NOTES {
        println!("At most {} notes per request; nothing was queued.", trash::MAX_NOTES);
        std::process::exit(1);
    }
    if !plan.rejected.is_empty() {
        println!("Fix the rejected names first; nothing was queued.");
        std::process::exit(1);
    }
    if plan.notes.is_empty() {
        println!("No note names given.");
        std::process::exit(1);
    }
    if !args.apply {
        println!("Re-run with --apply to ask Studio to move these {} notes.", plan.notes.len());
        return Ok(());
    }

    let request = trash::submit(store, &plan, Local::now())?;
    println!("Request {} queued (valid {} h).", request.id, trash::LIFETIME_HOURS);
    if mirror {
        println!("The mirror sync carries it to the Mac; Studio moves the notes and the receipt comes back here.");
        println!("See `wimm notes trash --pending`; cancel with `wimm notes trash --cancel {}`.", request.id);
        return Ok(());
    }
    wake_studio_and_report(store, &request.id, args.wait)
}

#[cfg(target_os = "macos")]
fn wake_studio_and_report(store: &Store, id: &str, wait: u64) -> Result<()> {
    trash::wake_studio();
    let deadline = Instant::now() + Duration::from_secs(wait);
    loop {
        if let Some(receipt) = trash::receipt(store, id)? {
            print_receipt(&receipt);
            let all_done = receipt.status == "done" && receipt.notes.iter().all(|n| n.result == "trashed");
            if !all_done {
                std::process::exit(1);
            }
            return Ok(());
        }
        if Instant::now() >= deadline {
            break;
        }
        std::thread::sleep(Duration::from_millis(250));
    }
    println!("No receipt yet: Studio is closed or busy. Nothing was moved; the request waits for Studio.");
    println!("See `wimm notes trash --pending`; cancel with `wimm notes trash --cancel {id}`.");
    Ok(())
}

#[cfg(not(target_os = "macos"))]
fn wake_studio_and_report(_store: &Store, id: &str, _wait: u64) -> Result<()> {
    println!("No receipt yet: only Studio on the Mac carries this out; the request waits for it.");
    println!("See `wimm notes trash --pending`; cancel with `wimm notes trash --cancel {id}`.");
    Ok(())
}

fn print_receipt(receipt: &trash::Receipt) {
    println!("Studio answered request {} ({}): {}", receipt.id, receipt.finished_at, receipt.status);
    for note in &receipt.notes {
        let detail = match (note.result.as_str(), note.cloud.as_deref()) {
            ("trashed", Some("sent")) => "in Trash; deletion sent to iCloud".to_string(),
            ("trashed", Some("queued")) => "in Trash; deletion queued for iCloud (sent at the next sync)".to_string(),
            ("trashed", Some("local")) => "in Trash; never was in iCloud".to_string(),
            ("trashed", Some("failed")) => {
                "in Trash, but its iCloud deletion could not be queued (sync ledger error): tell the user".to_string()
            }
            ("trashed", _) => "in Trash".to_string(),
            _ => format!("refused: {}", note.reason.as_deref().unwrap_or("no reason given")),
        };
        println!("  {}  {}", note.name, detail);
    }
}

fn trash_pending(store: &Store) -> Result<()> {
    let waiting = trash::waiting(store)?;
    if waiting.is_empty() {
        println!("No trash requests wait.");
    } else {
        println!("Waiting trash requests: {}", waiting.len());
        for request in &waiting {
            println!("  {}  made {}  expires {}", request.id, request.created_at, request.expires_at);
            for name in &request.names {
                println!("    {name}");
            }
        }
    }
    let receipts = trash::receipts(store)?;
    if !receipts.is_empty() {
        println!("Latest receipts:");
        for receipt in receipts.iter().take(10) {
            print_receipt(receipt);
        }
    }
    Ok(())
}

// MARK: - mcp, hud, info

/// `wimm-cli mcp` asks before it hands a session over.
fn check_mcp(store: Store) -> Result<()> {
    match McpServer::new(store).obstacle() {
        Some(reason) => bail!(reason),
        None => Ok(()),
    }
}

fn serve_mcp(store: Store, task_probe: bool) -> Result<()> {
    #[cfg(unix)]
    {
        // The client exiting normally closes stdin and ends the loop; a client
        // killed hard can leave the server reparented to launchd.
        // SAFETY: getppid has no preconditions.
        let parent = unsafe { libc::getppid() };
        std::thread::spawn(move || loop {
            std::thread::sleep(Duration::from_secs(10));
            // SAFETY: as above.
            if unsafe { libc::getppid() } != parent {
                std::process::exit(0);
            }
        });
    }
    let server = McpServer::new(store);
    let mut server = if task_probe { server.with_task_probe() } else { server };
    server.serve_stdio().context("serving MCP on stdio")
}

#[cfg(any(target_os = "macos", windows))]
fn open_hud(
    store: &Store,
    record: bool,
    edge: Option<String>,
    no_island: bool,
    format: Option<CliRecordFormat>,
) -> Result<()> {
    let executable = std::env::current_exe().context("locating this executable")?;
    let hud = executable.with_file_name(if cfg!(windows) { "wimm-hud.exe" } else { "wimm-hud" });
    if !hud.exists() {
        bail!("{} is not built (cargo build -p wimm-hud)", hud.display());
    }
    let mut command = std::process::Command::new(&hud);
    command.env(BASE_DIR_ENV, store.base_dir());
    if record {
        command.arg("--record");
    }
    if let Some(edge) = edge {
        command.args(["--edge", &edge]);
    }
    if no_island {
        command.arg("--no-island");
    }
    if let Some(format) = format {
        let format: RecordFormat = format.into();
        command.args(["--format", format.name()]);
    }
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        // `exec` only returns on failure.
        let error = command.exec();
        Err(error).with_context(|| format!("starting {}", hud.display()))
    }
    #[cfg(not(unix))]
    {
        // No `exec` here: the HUD runs on its own and this command returns.
        command.spawn().with_context(|| format!("starting {}", hud.display()))?;
        Ok(())
    }
}

fn info(store: Store) -> Result<()> {
    println!("library: {}", store.base_dir().display());
    println!("notes:   {}", store.recordings_dir().display());
    if store.is_swift_library() {
        println!("         this is the library of the Swift apps (Studio, wimm-cli)");
    }
    println!("private mode: {}", if privacy::is_private() { "on" } else { "off" });
    let mut library = Library::new(store);
    let notes = library.refresh()?;
    println!("{} note(s)", notes.len());
    for kind in [NoteKind::Audio, NoteKind::Text, NoteKind::Image, NoteKind::Pdf, NoteKind::Document] {
        let count = notes.iter().filter(|note| note.kind == kind).count();
        if count > 0 {
            println!("  {:<9} {count}", kind.as_str());
        }
    }
    if let (Some(newest), Some(oldest)) = (notes.first(), notes.last()) {
        println!(
            "from {} to {}",
            recall::format_date(oldest.date, false),
            recall::format_date(newest.date, false)
        );
    }
    Ok(())
}
