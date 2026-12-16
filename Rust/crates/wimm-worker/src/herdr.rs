//! Herdr (`hc`) is transport only: it copies the packet, starts the host's own
//! `cli.mjs start` in a terminal that outlives the connection, and carries the
//! receipt back. The Mac sends a run id and the packet's digest; which project
//! and which executable run was fixed on the host by `cli.mjs publish`.
//!
//! Nothing here decides to start a run: `deliver` is reached only by Studio's
//! `herdr` command, which Studio sends for the «Запустить» button.
use base64::{engine::general_purpose::STANDARD as BASE64, Engine};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    io::{Read, Write},
    os::unix::{
        fs::PermissionsExt,
        process::{CommandExt, ExitStatusExt},
    },
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::{mpsc, Mutex},
    thread,
    time::{Duration, Instant},
};
use uuid::Uuid;

/// Why a call gave no result.
#[derive(Debug, PartialEq)]
pub enum Failure {
    Failed(String),
    /// No receipt yet.
    Pending,
    /// The start ended without a receipt: there never will be one.
    Lost(String),
    /// The host answered with something that is not the contract.
    Format(String),
}
pub type Outcome<T> = Result<T, Failure>;

fn failed<T>(message: impl Into<String>) -> Outcome<T> {
    Err(Failure::Failed(message.into()))
}
fn words(list: &[&str]) -> Vec<String> {
    list.iter().map(|word| word.to_string()).collect()
}
fn head(text: &str, count: usize) -> String {
    text.chars().take(count).collect()
}
fn tail(text: &str, count: usize) -> String {
    let skip = text.chars().count().saturating_sub(count);
    text.chars().skip(skip).collect()
}

/// The adapter folder (`Services/WimmExecution` with its `exchange`) on a
/// machine Herdr knows by name. Studio checks the same rules before it stores
/// a place; these are the ones that decide what reaches `hc`.
#[derive(Clone, Debug, PartialEq)]
pub struct Place {
    pub machine: String,
    pub folder: String,
}
impl Place {
    pub fn new(machine: &str, folder: &str) -> Outcome<Self> {
        let (machine, folder) = (machine.trim(), folder.trim());
        let named = (1..=32).contains(&machine.len())
            && machine
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'-');
        if !named
            || folder.is_empty()
            || folder.len() > 512
            || folder.starts_with('-')
            || folder.chars().any(hidden)
        {
            return failed("Укажи имя компьютера из Herdr и папку адаптера на нём.");
        }
        Ok(Self {
            machine: machine.into(),
            folder: folder.into(),
        })
    }
    pub fn is_absolute(&self) -> bool {
        let f = self.folder.as_bytes();
        f.starts_with(b"/")
            || f.starts_with(b"\\\\")
            || (f.len() >= 3
                && f[0].is_ascii_alphabetic()
                && f[1] == b':'
                && (f[2] == b'\\' || f[2] == b'/'))
    }
}
/// Control and format characters (Unicode Cc and Cf).
fn hidden(c: char) -> bool {
    c.is_control()
        || matches!(c as u32,
            0xAD | 0x600..=0x605 | 0x61C | 0x6DD | 0x70F | 0x890..=0x891 | 0x8E2 | 0x180E
            | 0x200B..=0x200F | 0x202A..=0x202E | 0x2060..=0x2064 | 0x2066..=0x206F
            | 0xFEFF | 0xFFF9..=0xFFFB | 0x110BD | 0x110CD | 0x13430..=0x1343F
            | 0x1BCA0..=0x1BCA3 | 0x1D173..=0x1D17A | 0xE0001 | 0xE0020..=0xE007F)
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Route {
    contract_version: i64,
    executor: String,
    host: String,
    environment: String,
    context_snapshot: String,
    capabilities: Vec<String>,
}
impl Route {
    fn check(&self, needed: &[String]) -> Outcome<()> {
        let whole = self.contract_version == 1
            && [
                &self.executor,
                &self.host,
                &self.environment,
                &self.context_snapshot,
            ]
            .iter()
            .all(|field| !field.is_empty() && field.len() <= 256);
        if !whole {
            return failed("Неизвестная версия или неполный маршрут.");
        }
        let missing: Vec<&str> = needed
            .iter()
            .filter(|capability| !self.capabilities.contains(capability))
            .map(String::as_str)
            .collect();
        if !missing.is_empty() {
            return failed(format!(
                "Недоступно на {}: {}",
                self.host,
                missing.join(", ")
            ));
        }
        Ok(())
    }
}

/// What delivery reads of a request. The packet itself goes to the host whole.
#[derive(Deserialize)]
struct Packet {
    #[serde(rename = "runID")]
    run: String,
    matter: String,
    route: Route,
    #[serde(rename = "requiredCapabilities")]
    required: Vec<String>,
}

/// A run id becomes a file name and an argument: only the form Studio writes.
fn run_id(id: &str) -> Outcome<&str> {
    match Uuid::parse_str(id) {
        Ok(parsed) if parsed.hyphenated().to_string().to_uppercase() == id => Ok(id),
        _ => failed("Неверный номер попытки."),
    }
}
/// The host's own rule for a matter (`D12`); here it becomes a terminal label.
fn matter(text: &str) -> Outcome<&str> {
    let digits = text.strip_prefix('D').unwrap_or("");
    if digits.is_empty()
        || digits.len() > 9
        || digits.starts_with('0')
        || !digits.bytes().all(|b| b.is_ascii_digit())
    {
        return failed("Неверный номер дела.");
    }
    Ok(text)
}

#[derive(Deserialize)]
struct Refusal {
    message: String,
}
#[derive(Clone, Deserialize)]
struct Terminal {
    address: String,
    state: String,
    exit_code: Option<i64>,
}
#[derive(Deserialize)]
struct Reply {
    error: Option<Refusal>,
    code: Option<i64>,
    stdout: Option<String>,
    stderr: Option<String>,
    timed_out: Option<bool>,
    terminals: Option<Vec<Terminal>>,
}

/// One `hc` call: arguments and what is piped in; its exit status and output.
pub type Runner = dyn Fn(&[String], Option<&[u8]>) -> Outcome<(i32, Vec<u8>)> + Send + Sync;

/// How long one `hc` call may take before it is stopped.
const LIMIT: Duration = Duration::from_secs(90);

fn installed() -> Option<PathBuf> {
    let home = PathBuf::from(std::env::var_os("HOME")?);
    [
        home.join(".local/bin/hc"),
        "/opt/homebrew/bin/hc".into(),
        "/usr/local/bin/hc".into(),
    ]
    .into_iter()
    .find(|path| {
        path.metadata()
            .is_ok_and(|info| info.is_file() && info.permissions().mode() & 0o111 != 0)
    })
}

/// Runs `tool` and returns its exit status with stdout and stderr as one text,
/// in the order they were written. Past `limit` the program is stopped.
fn process(
    tool: &Path,
    arguments: &[String],
    input: Option<&[u8]>,
    limit: Duration,
) -> Outcome<(i32, Vec<u8>)> {
    let broken = |error: std::io::Error| Failure::Failed(format!("Не удалось запустить hc: {error}"));
    let (mut reader, writer) = std::io::pipe().map_err(broken)?;
    let mut command = Command::new(tool);
    // Studio chooses what the worker's environment holds; `hc` gets the same.
    command
        .args(arguments)
        .process_group(0)
        .env_remove("WIMM_TEST_MODE")
        .stdin(if input.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(writer.try_clone().map_err(broken)?)
        .stderr(writer);
    let mut child = command.spawn().map_err(broken)?;
    // Closes this side's ends of the pipe, so the read ends with the program.
    drop(command);
    let group = -(child.id() as i32);
    if let (Some(mut stdin), Some(bytes)) = (child.stdin.take(), input) {
        let bytes = bytes.to_vec();
        thread::spawn(move || {
            let _ = stdin.write_all(&bytes);
        });
    }
    let (tx, rx) = mpsc::channel();
    thread::spawn(move || {
        let mut output = Vec::new();
        let _ = reader.read_to_end(&mut output);
        let _ = tx.send(output);
    });
    let output = match rx.recv_timeout(limit) {
        Ok(output) => output,
        Err(_) => {
            // The child leads its own process group and is not reaped yet.
            unsafe {
                libc::kill(group, libc::SIGTERM);
            }
            rx.recv_timeout(Duration::from_secs(5)).unwrap_or_else(|_| {
                unsafe {
                    libc::kill(group, libc::SIGKILL);
                }
                Vec::new()
            })
        }
    };
    let status = child.wait().map_err(broken)?;
    Ok((status.code().or(status.signal()).unwrap_or(-1), output))
}

pub struct Herdr {
    run: Box<Runner>,
    /// One start at a time: the check for an earlier start and the start itself.
    starting: Mutex<()>,
}

impl Herdr {
    pub fn new(run: Box<Runner>) -> Self {
        Self {
            run,
            starting: Mutex::new(()),
        }
    }

    /// The real `hc`. `tool` is a test's choice; a test without one gets no Herdr.
    pub fn hc(tool: Option<PathBuf>, test: bool) -> Self {
        Self::new(Box::new(move |arguments: &[String], input: Option<&[u8]>| {
            let tool = match &tool {
                Some(tool) => tool.clone(),
                None if test => return failed("Herdr недоступен в тестах."),
                None => match installed() {
                    Some(tool) => tool,
                    None => return failed("Не найден hc (herdr-core) на этом Mac."),
                },
            };
            process(&tool, arguments, input, LIMIT)
        }))
    }

    /// One question: its `hc` calls are timed together.
    pub fn ask(&self) -> Ask<'_> {
        Ask {
            herdr: self,
            steps: Mutex::new(Vec::new()),
        }
    }

    /// One request from Studio and the body of the `herdr` event that answers
    /// it. `timing` says how long the question took here and each `hc` call of
    /// it, in milliseconds; it never holds packet text.
    pub fn answer(&self, ask: &Value) -> Value {
        let started = Instant::now();
        let question = self.ask();
        let mut reply = match question.perform(ask) {
            Ok(ok) => json!({ "ok": ok }),
            Err(failure) => {
                let (kind, message) = match failure {
                    Failure::Failed(message) => ("failed", message),
                    Failure::Pending => ("pending", String::new()),
                    Failure::Lost(message) => ("lost", message),
                    Failure::Format(message) => ("format", message),
                };
                json!({"error": {"kind": kind, "message": message}})
            }
        };
        let steps: Vec<Value> = question
            .steps
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .map(|(step, ms)| json!({"step": step, "ms": ms}))
            .collect();
        reply["timing"] = json!({"ms": started.elapsed().as_millis() as u64, "steps": steps});
        reply
    }
}

/// One question from Studio, and how long each `hc` call of it took.
pub struct Ask<'a> {
    herdr: &'a Herdr,
    steps: Mutex<Vec<(&'static str, u64)>>,
}

fn joined<T>(handle: thread::ScopedJoinHandle<'_, Outcome<T>>) -> Outcome<T> {
    handle
        .join()
        .unwrap_or_else(|_| failed("Сбой при обращении к Herdr."))
}

impl Ask<'_> {
    /// One `hc` call, timed under the name `step`.
    fn raw(
        &self,
        step: &'static str,
        arguments: &[String],
        input: Option<&[u8]>,
    ) -> Outcome<(i32, Vec<u8>)> {
        let started = Instant::now();
        let result = (self.herdr.run)(arguments, input);
        self.steps
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push((step, started.elapsed().as_millis() as u64));
        result
    }

    fn call(
        &self,
        step: &'static str,
        arguments: Vec<String>,
        input: Option<&[u8]>,
    ) -> Outcome<Reply> {
        let (status, output) = self.raw(step, &arguments, input)?;
        let Ok(reply) = serde_json::from_slice::<Reply>(&output) else {
            return failed(format!("Herdr не ответил (код {status})."));
        };
        if let Some(error) = &reply.error {
            return failed(format!("Herdr · {}", head(&error.message, 300)));
        }
        Ok(reply)
    }

    /// Runs a program on the machine without a terminal and returns what it printed.
    fn exec(
        &self,
        step: &'static str,
        place: &Place,
        cwd: bool,
        program: &[&str],
    ) -> Outcome<Vec<u8>> {
        let mut arguments = words(&["exec", "--json", "--on", &place.machine]);
        if cwd {
            arguments.extend(words(&["--cwd", &place.folder]));
        }
        arguments.push("--".into());
        arguments.extend(words(program));
        let reply = self.call(step, arguments, None)?;
        let text = |field: &Option<String>| {
            field
                .as_deref()
                .and_then(|encoded| BASE64.decode(encoded).ok())
                .unwrap_or_default()
        };
        if reply.code != Some(0) || reply.timed_out == Some(true) {
            let said = String::from_utf8_lossy(&text(&reply.stderr))
                .trim()
                .to_string();
            let said = if said.is_empty() {
                "команда не выполнена".to_string()
            } else {
                tail(&said, 300)
            };
            return failed(format!("{} · {said}", place.machine));
        }
        Ok(text(&reply.stdout))
    }

    fn adapter<T: DeserializeOwned>(
        &self,
        step: &'static str,
        place: &Place,
        arguments: &[&str],
    ) -> Outcome<T> {
        let mut program = vec!["node", "cli.mjs"];
        program.extend_from_slice(arguments);
        program.extend_from_slice(&["--exchange", "exchange"]);
        let data = self.exec(step, place, true, &program)?;
        if data.len() > 65536 + 16 {
            return failed("Пакет превышает лимит.");
        }
        serde_json::from_slice(&data).map_err(|_| {
            Failure::Format(format!("{} ответил не по договору.", place.machine))
        })
    }

    fn terminal(&self, id: &str, place: &Place) -> Outcome<Option<Terminal>> {
        let label = format!("wimm.run={id}");
        let found = self
            .call(
                "ls",
                words(&["ls", "--all", "--json", "--label", &label]),
                None,
            )?
            .terminals
            .unwrap_or_default();
        let prefix = format!("{}/", place.machine);
        let here: Vec<Terminal> = found
            .into_iter()
            .filter(|terminal| terminal.address.starts_with(&prefix))
            .collect();
        Ok(here
            .iter()
            .find(|terminal| terminal.state != "finished")
            .or(here.last())
            .cloned())
    }

    fn receipt(&self, place: &Place, id: &str) -> Outcome<Vec<Value>> {
        self.adapter("receipt", place, &["receipt", id])
    }

    /// `hc` starts a relative folder from wherever its core runs, which on
    /// Windows is not the home folder. Fix the folder once, when it is chosen.
    pub fn resolve(&self, place: &Place) -> Outcome<Place> {
        if place.is_absolute() {
            return Ok(place.clone());
        }
        let program = ["node", "-p", "require('os').homedir()"];
        let printed = self.exec("home", place, false, &program)?;
        let home = String::from_utf8_lossy(&printed).trim().to_string();
        if home.is_empty() {
            return failed(format!("{} не назвал домашнюю папку.", place.machine));
        }
        let separator = if home.contains('\\') { '\\' } else { '/' };
        Place::new(&place.machine, &format!("{home}{separator}{}", place.folder))
    }

    pub fn routes(&self, place: &Place) -> Outcome<Vec<Route>> {
        self.adapter("routes", place, &["routes"])
    }

    /// True when this call started the run, false when the attempt was started before.
    pub fn deliver(&self, place: &Place, request: &Value) -> Outcome<bool> {
        let Ok(packet) = Packet::deserialize(request) else {
            return failed("Неполный запрос.");
        };
        let id = run_id(&packet.run)?;
        let matter = matter(&packet.matter)?;
        packet.route.check(&packet.required)?;
        let _one = self.herdr.starting.lock().unwrap_or_else(|e| e.into_inner());
        // The three answers a start needs do not depend on each other, so they
        // are asked at once. All three are known before anything is written.
        let (routes, events, terminal) = thread::scope(|scope| {
            let routes = scope.spawn(|| self.routes(place));
            let events = scope.spawn(|| self.receipt(place, id));
            let terminal = self.terminal(id, place);
            (joined(routes), joined(events), terminal)
        });
        if !routes?.contains(&packet.route) {
            return failed("Маршрут или версия проекта изменились.");
        }
        // An attempt that left a receipt or a terminal is never started again.
        if !events?.is_empty() || terminal?.is_some() {
            return Ok(false);
        }
        let Ok(data) = serde_json::to_vec(request) else {
            return failed("Неполный запрос.");
        };
        if data.len() > 65536 {
            return failed("Запрос слишком большой.");
        }
        let (machine, folder) = (place.machine.as_str(), place.folder.as_str());
        let file = format!("exchange/{id}.request.json");
        self.call(
            "write",
            words(&["file", "write", "--json", "--on", machine, "--cwd", folder, &file]),
            Some(&data),
        )?;
        // The digest is of the bytes just written: the host starts nothing else.
        let digest: String = Sha256::digest(&data)
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        self.call(
            "run",
            words(&[
                "run",
                "--bg",
                "--json",
                "--on",
                machine,
                "--cwd",
                folder,
                "--no-parent",
                "--label",
                &format!("wimm.run={id}"),
                "--label",
                &format!("wimm.matter={matter}"),
                "--",
                "node",
                "cli.mjs",
                "start",
                id,
                "--approval",
                &digest,
                "--exchange",
                "exchange",
            ]),
            None,
        )?;
        Ok(true)
    }

    pub fn status(&self, place: &Place, id: &str) -> Outcome<Vec<Value>> {
        let id = run_id(id)?;
        let events = self.receipt(place, id)?;
        if !events.is_empty() {
            return Ok(events);
        }
        let terminal = match self.terminal(id, place)? {
            Some(terminal) if terminal.state == "finished" => terminal,
            _ => return Err(Failure::Pending),
        };
        // It ended before the host claimed the attempt: nothing ran, and the
        // screen says why (a changed project, a route that is not published).
        let screen = self
            .raw("read", &words(&["read", &terminal.address]), None)
            .map(|(_, output)| String::from_utf8_lossy(&output).into_owned())
            .unwrap_or_default();
        let lines: Vec<&str> = screen
            .split(['\n', '\r', '\u{b}', '\u{c}', '\u{85}', '\u{2028}', '\u{2029}'])
            .filter(|line| !line.is_empty())
            .collect();
        let last = lines[lines.len().saturating_sub(3)..].join(" · ");
        let code = terminal
            .exit_code
            .map(|code| format!(" (код {code})"))
            .unwrap_or_default();
        let why = if last.is_empty() {
            ".".to_string()
        } else {
            format!(". {}", tail(&last, 300))
        };
        Err(Failure::Lost(format!(
            "Запуск на {} завершился без квитанции{code}{why}",
            place.machine
        )))
    }

    fn perform(&self, ask: &Value) -> Outcome<Value> {
        #[derive(Deserialize)]
        struct Ask {
            action: String,
            machine: String,
            folder: String,
            id: Option<String>,
            request: Option<Value>,
        }
        let Ok(ask) = Ask::deserialize(ask) else {
            return failed("Неизвестный запрос к Herdr.");
        };
        let place = Place::new(&ask.machine, &ask.folder)?;
        Ok(match (ask.action.as_str(), ask.id, ask.request) {
            ("resolve", None, None) => json!({"folder": self.resolve(&place)?.folder}),
            ("routes", None, None) => json!({"routes": self.routes(&place)?}),
            ("deliver", None, Some(request)) => {
                json!({"started": self.deliver(&place, &request)?})
            }
            ("status", Some(id), None) => json!({"events": self.status(&place, &id)?}),
            _ => return failed("Неизвестный запрос к Herdr."),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{collections::HashMap, fs, sync::Arc};

    /// Stands in for `hc` and the adapter on the other computer. No process, no network.
    #[derive(Default)]
    struct Host {
        calls: Vec<Vec<String>>,
        files: HashMap<String, Vec<u8>>,
        routes: Value,
        events: Vec<Value>,
        terminals: HashMap<String, (String, Option<i64>)>,
        screen: String,
        failure: Option<String>,
    }
    impl Host {
        fn run(&mut self, arguments: &[String], input: Option<&[u8]>) -> (i32, Vec<u8>) {
            self.calls.push(arguments.to_vec());
            let reply = |value: Value| (0, serde_json::to_vec(&value).unwrap());
            if let Some(failure) = &self.failure {
                let refusal = json!({"error": {"kind": "unavailable", "message": failure}});
                return (1, serde_json::to_vec(&refusal).unwrap());
            }
            let first = arguments[0].as_str();
            assert!(first == "read" || first == "ls" || arguments.iter().any(|a| a == "box"));
            let label = arguments
                .iter()
                .find_map(|a| a.strip_prefix("wimm.run="))
                .map(str::to_string);
            match first {
                "exec" => {
                    let program: Vec<&str> = arguments
                        .iter()
                        .skip_while(|a| *a != "--")
                        .skip(1)
                        .map(String::as_str)
                        .collect();
                    let printed = if program[..2] == ["node", "-p"] {
                        b"C:\\Users\\Test\r\n".to_vec()
                    } else {
                        let cwd = arguments
                            .iter()
                            .position(|a| a == "--cwd")
                            .map(|i| arguments[i + 1].as_str());
                        assert_eq!(cwd, Some("C:\\Users\\Test\\adapter"));
                        assert_eq!(program[program.len() - 2..], ["--exchange", "exchange"]);
                        if program[2] == "routes" {
                            serde_json::to_vec(&self.routes).unwrap()
                        } else {
                            let own: Vec<&Value> = self
                                .events
                                .iter()
                                .filter(|event| event["runID"] == program[3])
                                .collect();
                            serde_json::to_vec(&own).unwrap()
                        }
                    };
                    reply(json!({"code": 0, "stdout": BASE64.encode(printed), "stderr": "", "timed_out": false}))
                }
                "file" => {
                    let bytes = input.unwrap_or_default();
                    self.files
                        .insert(arguments.last().unwrap().clone(), bytes.to_vec());
                    reply(json!({"bytes": bytes.len()}))
                }
                "run" => {
                    self.terminals
                        .insert(label.unwrap(), ("live".to_string(), None));
                    reply(json!({"address": "box/t1", "state": "live"}))
                }
                "ls" => {
                    let found: Vec<Value> = self
                        .terminals
                        .get(&label.unwrap())
                        .map(|(state, code)| json!({"address": "box/t1", "state": state, "exit_code": code}))
                        .into_iter()
                        .collect();
                    reply(json!({"terminals": found}))
                }
                "read" => (0, self.screen.clone().into_bytes()),
                _ => (2, Vec::new()),
            }
        }
    }
    fn herdr(host: &Arc<Mutex<Host>>) -> Herdr {
        let host = host.clone();
        Herdr::new(Box::new(move |arguments: &[String], input: Option<&[u8]>| {
            Ok(host.lock().unwrap().run(arguments, input))
        }))
    }
    fn route(snapshot: &str) -> Value {
        json!({"contractVersion": 1, "executor": "fixture", "host": "Box", "environment": "demo",
            "contextSnapshot": snapshot, "capabilities": ["readOnly", "analysis"]})
    }
    fn request(route: &Value, id: &str) -> Value {
        json!({"contractVersion": 1, "runID": id, "matter": "D12", "route": route,
            "prompt": "check", "acceptance": "proof", "context": "",
            "requiredCapabilities": ["analysis", "readOnly"], "permissions": ["read"],
            "restrictions": ["noProjectWrites"]})
    }
    fn message(failure: Failure) -> String {
        match failure {
            Failure::Failed(text) | Failure::Lost(text) | Failure::Format(text) => text,
            Failure::Pending => String::new(),
        }
    }
    const ID: &str = "A1234567-0000-0000-0000-000000000001";

    #[test]
    fn place_rules() {
        let place = Place::new(" sofia-01 ", "C:\\Users\\User\\Projects\\wimm adapter").unwrap();
        assert_eq!(place.machine, "sofia-01");
        assert!(place.is_absolute());
        assert!(Place::new("box", "/srv/adapter").unwrap().is_absolute());
        assert!(Place::new("box", "\\\\share\\adapter").unwrap().is_absolute());
        assert!(!Place::new("box", "Projects/adapter").unwrap().is_absolute());
        assert!(!Place::new("box", "C:adapter").unwrap().is_absolute());
        for (machine, folder) in [
            ("Bad Name", "x"),
            ("", "x"),
            ("box", ""),
            ("box", "--cwd"),
            ("box", "a\u{7}b"),
            ("box", "a\u{200b}b"),
            ("a-name-longer-than-thirty-two-chars-", "x"),
        ] {
            assert!(Place::new(machine, folder).is_err(), "{machine} {folder}");
        }
        assert!(Place::new("box", &"x".repeat(513)).is_err());
    }

    #[test]
    fn delivery_starts_once_and_reads_the_receipt() {
        let host = Arc::new(Mutex::new(Host::default()));
        host.lock().unwrap().routes = json!([route("v1")]);
        let owner = herdr(&host);
        let herdr = owner.ask();
        let starts = || {
            let host = host.lock().unwrap();
            host.calls.iter().filter(|call| call[0] == "run").count()
        };
        let place = herdr.resolve(&Place::new("box", "adapter").unwrap()).unwrap();
        assert_eq!(place.folder, "C:\\Users\\Test\\adapter");
        assert_eq!(herdr.resolve(&place).unwrap(), place);
        let routes = serde_json::to_value(herdr.routes(&place).unwrap()).unwrap();
        assert_eq!(routes, json!([route("v1")]));

        // A request that never reaches the host: stale route, bad id, bad matter.
        let stale = herdr.deliver(&place, &request(&route("v2"), ID));
        assert_eq!(
            stale,
            Err(Failure::Failed(
                "Маршрут или версия проекта изменились.".into()
            ))
        );
        assert!(herdr
            .deliver(&place, &request(&route("v1"), &ID.to_lowercase()))
            .is_err());
        let mut odd = request(&route("v1"), ID);
        odd["matter"] = json!("D12 --on other");
        assert!(herdr.deliver(&place, &odd).is_err());
        let mut tests = request(&route("v1"), ID);
        tests["requiredCapabilities"] = json!(["analysis", "readOnly", "tests"]);
        assert_eq!(
            herdr.deliver(&place, &tests),
            Err(Failure::Failed("Недоступно на Box: tests".into()))
        );
        assert_eq!(starts(), 0);
        assert!(host.lock().unwrap().files.is_empty());

        let request = request(&route("v1"), ID);
        assert_eq!(herdr.deliver(&place, &request), Ok(true));
        let (packet, start) = {
            let host = host.lock().unwrap();
            let packet = host.files[&format!("exchange/{ID}.request.json")].clone();
            let start = host.calls.iter().rfind(|call| call[0] == "run").unwrap().clone();
            (packet, start)
        };
        assert_eq!(serde_json::from_slice::<Value>(&packet).unwrap(), request);
        let digest: String = Sha256::digest(&packet)
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        assert_eq!(
            start[start.len() - 9..],
            ["--", "node", "cli.mjs", "start", ID, "--approval", digest.as_str(), "--exchange", "exchange"]
        );
        let label = format!("wimm.run={ID}");
        for word in ["--bg", "--no-parent", "wimm.matter=D12", label.as_str()] {
            assert!(start.iter().any(|a| a == word), "{word}");
        }
        assert_eq!(herdr.deliver(&place, &request), Ok(false));
        assert_eq!(starts(), 1);

        assert_eq!(herdr.status(&place, ID), Err(Failure::Pending));
        assert!(herdr.status(&place, &ID.to_lowercase()).is_err());
        {
            let mut host = host.lock().unwrap();
            host.terminals
                .insert(ID.into(), ("finished".into(), Some(1)));
            host.screen = "first\r\nsecond\nthird\nUnsupported route or stale snapshot\n".into();
        }
        match herdr.status(&place, ID) {
            Err(Failure::Lost(text)) => {
                assert!(text.contains("код 1") && text.contains("stale snapshot"), "{text}");
                assert!(text.contains("second · third") && !text.contains("first"), "{text}");
            }
            other => panic!("{other:?}"),
        }
        host.lock().unwrap().events = vec![
            json!({"runID": ID, "sequence": 1, "state": "В работе"}),
            json!({"runID": "B1234567-0000-0000-0000-000000000002", "sequence": 1}),
            json!({"runID": ID, "sequence": 2, "state": "Получен ответ"}),
        ];
        let events = herdr.status(&place, ID).unwrap();
        assert_eq!(events.len(), 2);
        assert_eq!(events[1]["sequence"], 2);
        assert_eq!(herdr.deliver(&place, &request), Ok(false));
        assert_eq!(starts(), 1);

        host.lock().unwrap().failure = Some("cannot reach box".into());
        assert!(message(herdr.routes(&place).unwrap_err()).contains("cannot reach box"));
        let none = Herdr::hc(None, true);
        assert_eq!(
            none.ask().routes(&place).map(|_| ()),
            Err(Failure::Failed("Herdr недоступен в тестах.".into()))
        );
    }

    #[test]
    fn answers_studio() {
        let host = Arc::new(Mutex::new(Host::default()));
        host.lock().unwrap().routes = json!([route("v1")]);
        let herdr = herdr(&host);
        let ask = |action: &str, more: Value| {
            let mut ask = json!({"action": action, "machine": "box", "folder": "C:\\Users\\Test\\adapter"});
            for (key, value) in more.as_object().unwrap() {
                ask[key.as_str()] = value.clone();
            }
            herdr.answer(&ask)
        };
        let resolved = herdr.answer(&json!({"action": "resolve", "machine": "box", "folder": "adapter"}));
        assert_eq!(resolved["ok"], json!({"folder": "C:\\Users\\Test\\adapter"}));
        assert_eq!(resolved["timing"]["steps"][0]["step"], "home");
        assert!(resolved["timing"]["ms"].is_u64());
        assert_eq!(ask("routes", json!({}))["ok"], json!({"routes": [route("v1")]}));
        // A start: the three checks (in any order), then the packet, then the run.
        let started = ask("deliver", json!({"request": request(&route("v1"), ID)}));
        assert_eq!(started["ok"], json!({"started": true}));
        let steps: Vec<&str> = started["timing"]["steps"]
            .as_array()
            .unwrap()
            .iter()
            .map(|step| step["step"].as_str().unwrap())
            .collect();
        let mut checks = steps[..3].to_vec();
        checks.sort();
        assert_eq!(checks, ["ls", "receipt", "routes"]);
        assert_eq!(steps[3..], ["write", "run"]);
        assert!(!started.to_string().contains("proof"));
        let again = ask("deliver", json!({"request": request(&route("v1"), ID)}));
        assert_eq!(again["ok"], json!({"started": false}));
        assert_eq!(ask("status", json!({"id": ID}))["error"]["kind"], "pending");
        host.lock()
            .unwrap()
            .terminals
            .insert(ID.into(), ("finished".into(), None));
        assert_eq!(ask("status", json!({"id": ID}))["error"]["kind"], "lost");
        host.lock().unwrap().events = vec![json!({"runID": ID, "sequence": 1})];
        assert_eq!(
            ask("status", json!({"id": ID}))["ok"],
            json!({"events": [{"runID": ID, "sequence": 1}]})
        );
        host.lock().unwrap().routes = json!({"not": "routes"});
        assert_eq!(ask("routes", json!({}))["error"]["kind"], "format");
        let calls = host.lock().unwrap().calls.len();
        for odd in [
            json!({"action": "start", "machine": "box", "folder": "x"}),
            json!({"action": "deliver", "machine": "box", "folder": "x"}),
            json!({"action": "routes", "machine": "Bad Name", "folder": "x"}),
            json!({"action": "routes", "machine": "box", "folder": "--cwd"}),
            json!({"action": "routes"}),
        ] {
            assert_eq!(herdr.answer(&odd)["error"]["kind"], "failed", "{odd}");
        }
        assert_eq!(host.lock().unwrap().calls.len(), calls);
    }

    #[test]
    fn runs_a_program_within_the_limit() {
        let dir = std::env::temp_dir().join(format!("worker-hc-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        let script = |name: &str, body: &str| {
            let path = dir.join(name);
            fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
            fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
            path
        };
        let echo = script("echo", "cat\necho \" $1\" >&2\nexit 3");
        let (status, output) =
            process(&echo, &words(&["said"]), Some(b"piped"), Duration::from_secs(20)).unwrap();
        assert_eq!((status, output.as_slice()), (3, b"piped said\n".as_slice()));
        let (status, output) = process(&echo, &[], None, Duration::from_secs(20)).unwrap();
        assert_eq!((status, output.as_slice()), (3, b" \n".as_slice()));

        let slow = script("slow", "sleep 30");
        let started = Instant::now();
        let (status, _) = process(&slow, &[], None, Duration::from_millis(300)).unwrap();
        assert_eq!(status, libc::SIGTERM);
        assert!(started.elapsed() < Duration::from_secs(10));
        assert!(process(&dir.join("missing"), &[], None, LIMIT).is_err());
        fs::remove_dir_all(dir).unwrap();
    }
}
