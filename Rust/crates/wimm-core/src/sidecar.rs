//! The one read-modify-write door for a `.meta.json` sidecar.
//!
//! A sidecar is shared between writers (recorder, transcription, sync, analysis),
//! in this process and in the Swift apps. Every write here merges into what is on
//! disk while holding an in-process mutex and the same cross-process `flock`
//! stripe files the Swift `SidecarFileLock` uses, so both implementations
//! serialize on one sidecar.

#[cfg(unix)]
use std::ffi::CString;
use std::fs;
use std::io::{self, Write};
#[cfg(unix)]
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
#[cfg(unix)]
use std::path::PathBuf;
#[cfg(unix)]
use std::sync::atomic::AtomicBool;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;

use anyhow::{bail, Context, Result};
use serde_json::{json, Map, Value};

pub type Sidecar = Map<String, Value>;

static IN_PROCESS: Mutex<()> = Mutex::new(());
static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

#[cfg(unix)]
const STRIPE_COUNT: u64 = 64;
#[cfg(unix)]
const LOCK_DIRECTORY_NAME: &str = "wimm-sidecar-locks";

/// Reads the sidecar, lets `mutation` change it and writes it back when
/// `mutation` returns true. Returns whether the file was written.
///
/// Goes on without the cross-process lock when there is none, so it is for a note
/// that this program is making. A change to an existing note takes `lock_existing`.
/// Do not call another sidecar writer from inside `mutation`: the lock is not
/// recursive.
pub fn mutate(path: &Path, mutation: impl FnOnce(&mut Sidecar) -> bool) -> Result<bool> {
    let _guard = IN_PROCESS.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    let _file_lock = FileLock::acquire(path);

    let before = load(path)?;
    let mut current = before.clone();
    if !mutation(&mut current) {
        return Ok(false);
    }
    store(path, before, current)
}

/// Only a missing file or one of no bytes is an empty sidecar. An unreadable one
/// is an error, or the next write would replace everything it held.
fn load(path: &Path) -> Result<Sidecar> {
    match fs::read(path) {
        Ok(bytes) if bytes.is_empty() => Ok(Sidecar::new()),
        Ok(bytes) => match serde_json::from_slice::<Value>(&bytes) {
            Ok(Value::Object(map)) => Ok(map),
            Ok(_) => bail!("sidecar is not a JSON object: {}", path.display()),
            Err(error) => bail!("sidecar is not valid JSON ({error}): {}", path.display()),
        },
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(Sidecar::new()),
        Err(error) => Err(error).with_context(|| format!("reading {}", path.display())),
    }
}

/// Writes nothing when nothing changed: every write uploads the sidecar and makes
/// the secretary read the note again.
fn store(path: &Path, before: Sidecar, current: Sidecar) -> Result<bool> {
    let (before, current) = (Value::Object(before), Value::Object(current));
    let mode = fs::metadata(path).ok().map(|now| now.permissions());
    if mode.is_some() && before != json!({}) && same_value(&before, &current) {
        return Ok(false);
    }
    // Keys are written sorted, as the Swift writer does. Sorted explicitly: with
    // serde_json's `preserve_order` feature (GPUI turns it on for the whole
    // build) a map keeps insertion order instead.
    let mut document = current;
    document.sort_all_objects();
    let mut data = serde_json::to_vec_pretty(&document)?;
    data.push(b'\n');
    write_atomically(path, &data, mode).with_context(|| format!("writing {}", path.display()))?;
    Ok(true)
}

/// `60` and `60.0` are the same value, `1` and `true` are not.
pub(crate) fn same_value(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Number(x), Value::Number(y)) => x == y || (x.is_f64() != y.is_f64() && x.as_f64() == y.as_f64()),
        (Value::Array(x), Value::Array(y)) => x.len() == y.len() && x.iter().zip(y).all(|(x, y)| same_value(x, y)),
        (Value::Object(x), Value::Object(y)) => {
            x.len() == y.len() && x.iter().all(|(key, x)| y.get(key).is_some_and(|y| same_value(x, y)))
        }
        _ => a == b,
    }
}

/// Why an existing note was left as it is.
#[cfg(any(target_os = "macos", target_os = "ios"))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Refusal {
    /// The note's file is not there, and its sidecar says nothing.
    Missing,
    /// Another program could write at the same time.
    Locked,
    Unreadable,
    /// It is no longer what the change was made from.
    Changed,
    NotSaved,
}

/// The sidecar of an existing note, which no other writer changes until this is
/// dropped. The lock is not recursive.
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub(crate) struct Locked<'a> {
    pub(crate) fields: Sidecar,
    path: &'a Path,
    _file_lock: FileLock,
    _guard: std::sync::MutexGuard<'static, ()>,
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
pub(crate) fn lock_existing<'a>(note: &Path, path: &'a Path) -> Result<Locked<'a>, Refusal> {
    let guard = IN_PROCESS.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    let file_lock = FileLock::acquire(path).ok_or(Refusal::Locked)?;
    let fields = load(path).map_err(|_| Refusal::Unreadable)?;
    if fields.is_empty() && !note.is_file() {
        return Err(Refusal::Missing);
    }
    Ok(Locked { fields, path, _file_lock: file_lock, _guard: guard })
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
impl Locked<'_> {
    pub(crate) fn store(&self, fields: Sidecar) -> Result<bool, Refusal> {
        store(self.path, self.fields.clone(), fields).map_err(|_| Refusal::NotSaved)
    }
}

/// Sets top-level keys, keeping every other key.
pub fn upsert(path: &Path, updates: Sidecar) -> Result<()> {
    if updates.is_empty() {
        return Ok(());
    }
    mutate(path, |current| {
        current.extend(updates);
        true
    })?;
    Ok(())
}

/// The sidecar as it is on disk; `None` when missing or not a JSON object.
pub fn read(path: &Path) -> Option<Sidecar> {
    match serde_json::from_slice::<Value>(&fs::read(path).ok()?).ok()? {
        Value::Object(map) => Some(map),
        _ => None,
    }
}

/// Replaces the file by a rename. `permissions` are those of the new file, else the usual ones.
pub(crate) fn write_atomically(path: &Path, data: &[u8], permissions: Option<fs::Permissions>) -> io::Result<()> {
    let dir = path.parent().unwrap_or_else(|| Path::new("."));
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    // Hidden, so a listing that runs between the write and the rename skips it.
    let temp = dir.join(format!(
        ".{name}.tmp-{}-{}",
        std::process::id(),
        TEMP_COUNTER.fetch_add(1, Ordering::Relaxed)
    ));
    let result = (|| {
        let mut file = fs::File::create(&temp)?;
        if let Some(permissions) = permissions {
            file.set_permissions(permissions)?;
        }
        file.write_all(data)?;
        file.sync_all()?;
        fs::rename(&temp, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result
}

// MARK: - Cross-process lock

#[cfg(not(unix))]
struct FileLock;

#[cfg(not(unix))]
impl FileLock {
    fn acquire(_sidecar: &Path) -> Option<FileLock> {
        None
    }
}

#[cfg(unix)]
struct FileLock {
    fd: libc::c_int,
}

#[cfg(unix)]
impl FileLock {
    /// Opens and locks the stripe file for `sidecar`. If that fails the write
    /// proceeds under the in-process mutex alone; the first failure is reported.
    fn acquire(sidecar: &Path) -> Option<FileLock> {
        let lock_path = lock_file_path(sidecar);
        if let Some(dir) = lock_path.parent() {
            let _ = fs::create_dir_all(dir);
        }
        let c_path = CString::new(lock_path.as_os_str().as_bytes()).ok()?;
        let mut last_error = 0;
        for _ in 0..8 {
            // SAFETY: plain POSIX calls on a path we own and the descriptor they return.
            unsafe {
                let fd = libc::open(
                    c_path.as_ptr(),
                    libc::O_CREAT | libc::O_RDWR | libc::O_CLOEXEC,
                    0o600 as libc::c_uint,
                );
                if fd < 0 {
                    last_error = io::Error::last_os_error().raw_os_error().unwrap_or(0);
                    break;
                }
                let mut result;
                loop {
                    result = libc::flock(fd, libc::LOCK_EX);
                    let interrupted = result != 0
                        && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted;
                    if !interrupted {
                        break;
                    }
                }
                if result != 0 {
                    last_error = io::Error::last_os_error().raw_os_error().unwrap_or(0);
                    libc::close(fd);
                    break;
                }
                // The OS may clean old temp files: a lock on an unlinked inode
                // would not exclude a process that opens the new file.
                let mut held: libc::stat = std::mem::zeroed();
                let mut on_disk: libc::stat = std::mem::zeroed();
                if libc::fstat(fd, &mut held) == 0
                    && libc::stat(c_path.as_ptr(), &mut on_disk) == 0
                    && held.st_dev == on_disk.st_dev
                    && held.st_ino == on_disk.st_ino
                {
                    return Some(FileLock { fd });
                }
                libc::flock(fd, libc::LOCK_UN);
                libc::close(fd);
            }
        }
        static REPORTED: AtomicBool = AtomicBool::new(false);
        if !REPORTED.swap(true, Ordering::Relaxed) {
            let reason = if last_error == 0 {
                "lock file kept changing".to_string()
            } else {
                io::Error::from_raw_os_error(last_error).to_string()
            };
            eprintln!(
                "[wimm] sidecar cross-process lock unavailable ({}): {reason}; using in-process lock only",
                lock_path.display()
            );
        }
        None
    }
}

#[cfg(unix)]
impl Drop for FileLock {
    fn drop(&mut self) {
        // SAFETY: `fd` is the descriptor `acquire` opened and locked.
        unsafe {
            libc::flock(self.fd, libc::LOCK_UN);
            libc::close(self.fd);
        }
    }
}

/// `<Darwin user temp dir>/wimm-sidecar-locks`: the same for every unsandboxed
/// process of the user, whatever `TMPDIR` says, and never inside the library.
#[cfg(unix)]
fn lock_directory() -> PathBuf {
    darwin_user_temp_dir().unwrap_or_else(std::env::temp_dir).join(LOCK_DIRECTORY_NAME)
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
fn darwin_user_temp_dir() -> Option<PathBuf> {
    let mut buffer = vec![0u8; libc::PATH_MAX as usize];
    // SAFETY: `confstr` writes at most `buffer.len()` bytes, NUL-terminated.
    let length = unsafe {
        libc::confstr(libc::_CS_DARWIN_USER_TEMP_DIR, buffer.as_mut_ptr().cast(), buffer.len())
    };
    if length == 0 || length > buffer.len() {
        return None;
    }
    let end = buffer.iter().position(|&b| b == 0).unwrap_or(buffer.len());
    Some(PathBuf::from(std::ffi::OsStr::from_bytes(&buffer[..end])))
}

#[cfg(all(unix, not(any(target_os = "macos", target_os = "ios"))))]
fn darwin_user_temp_dir() -> Option<PathBuf> {
    None
}

/// The stripe lock file guarding `sidecar`: FNV-1a of its path, with the parent
/// directory resolved (the sidecar itself may not exist yet), modulo 64.
#[cfg(unix)]
fn lock_file_path(sidecar: &Path) -> PathBuf {
    lock_directory().join(format!("sidecar-{:02}.lock", stripe(&lock_key(sidecar))))
}

#[cfg(unix)]
fn stripe(key: &str) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in key.as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    hash % STRIPE_COUNT
}

#[cfg(unix)]
fn lock_key(sidecar: &Path) -> String {
    let absolute = if sidecar.is_absolute() {
        sidecar.to_path_buf()
    } else {
        std::env::current_dir().map(|cwd| cwd.join(sidecar)).unwrap_or_else(|_| sidecar.to_path_buf())
    };
    let parent = absolute.parent().unwrap_or_else(|| Path::new("/"));
    let parent = parent.canonicalize().unwrap_or_else(|_| parent.to_path_buf());
    let name = absolute.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    file_system_spelling(format!("{}/{name}", foundation_spelling(&parent.to_string_lossy()).trim_end_matches('/')))
}

/// `path` as Foundation spells it, for a file that need not be there.
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub(crate) fn foundation_path(path: &Path) -> String {
    file_system_spelling(foundation_spelling(&path.to_string_lossy()))
}

/// `й` as two characters, as Apple's file systems spell it. Swift hashes that spelling.
#[cfg(any(target_os = "macos", target_os = "ios"))]
fn file_system_spelling(path: String) -> String {
    use std::ffi::{c_char, c_void, CStr};
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFStringCreateWithBytes(allocator: *const c_void, bytes: *const u8, length: isize, encoding: u32, external: u8) -> *const c_void;
        fn CFStringGetFileSystemRepresentation(string: *const c_void, buffer: *mut c_char, size: isize) -> u8;
        fn CFRelease(object: *const c_void);
    }
    const UTF8: u32 = 0x0800_0100;
    if path.is_ascii() {
        return path;
    }
    // No letter grows more than threefold.
    let mut buffer = vec![0 as c_char; path.len() * 4 + 1];
    // SAFETY: the string is made from `path`'s own bytes and released here once; the
    // result is written NUL-terminated within `buffer`, or not at all.
    unsafe {
        let string = CFStringCreateWithBytes(std::ptr::null(), path.as_ptr(), path.len() as isize, UTF8, 0);
        if string.is_null() {
            return path;
        }
        let written = CFStringGetFileSystemRepresentation(string, buffer.as_mut_ptr(), buffer.len() as isize) != 0;
        CFRelease(string);
        if written { CStr::from_ptr(buffer.as_ptr()).to_string_lossy().into_owned() } else { path }
    }
}

#[cfg(all(unix, not(any(target_os = "macos", target_os = "ios"))))]
fn file_system_spelling(path: String) -> String {
    path
}

/// Foundation's `resolvingSymlinksInPath` drops the `/private` prefix of
/// `/private/var`, `/private/tmp` and `/private/etc`; the Swift side hashes that
/// spelling, so the same sidecar must hash to the same stripe here.
#[cfg(unix)]
fn foundation_spelling(path: &str) -> String {
    for prefix in ["/private/var", "/private/tmp", "/private/etc"] {
        if path == prefix || path.starts_with(&format!("{prefix}/")) {
            return path["/private".len()..].to_string();
        }
    }
    path.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn merges_instead_of_replacing() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.meta.json");
        fs::write(&path, r#"{"syncId":"abc","transcription":{"transcript":"привет"}}"#).unwrap();

        let mut updates = Sidecar::new();
        updates.insert("recordingId".into(), json!("X"));
        upsert(&path, updates).unwrap();

        let stored = read(&path).unwrap();
        assert_eq!(stored["syncId"], "abc");
        assert_eq!(stored["recordingId"], "X");
        assert_eq!(stored["transcription"]["transcript"], "привет");
        // Sorted keys, nested objects included, whatever order they were inserted in.
        mutate(&path, |m| {
            m.insert("origin".into(), json!({"platform": "macOS", "device": "Mac"}));
            m.insert("audioInput".into(), json!({"name": "Mic"}));
            true
        })
        .unwrap();
        let text = fs::read_to_string(&path).unwrap();
        let position = |key: &str| text.find(&format!("\"{key}\"")).unwrap();
        assert!(position("audioInput") < position("origin"));
        assert!(position("origin") < position("recordingId"));
        assert!(position("recordingId") < position("syncId"));
        assert!(position("device") < position("platform"));
    }

    #[test]
    fn missing_file_starts_empty_and_false_writes_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("b.meta.json");
        assert!(!mutate(&path, |_| false).unwrap());
        assert!(!path.exists());
        assert!(mutate(&path, |m| {
            m.insert("k".into(), json!(1));
            true
        })
        .unwrap());
        assert_eq!(read(&path).unwrap()["k"], 1);
    }

    #[test]
    fn corrupt_sidecar_is_never_overwritten() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("c.meta.json");
        fs::write(&path, "{ not json").unwrap();
        assert!(mutate(&path, |m| {
            m.insert("k".into(), json!(1));
            true
        })
        .is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), "{ not json");
    }

    /// Every write uploads the sidecar and makes the secretary read the note again.
    #[test]
    fn a_sidecar_that_would_say_the_same_is_not_written() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.meta.json");
        let text = r#"{"duration":60.0,"isComplete":true,"noteCard":{"tags":[1]}}"#;
        fs::write(&path, text).unwrap();
        let set = |key: &str, value: Value| mutate(&path, |m| { m.insert(key.into(), value); true }).unwrap();
        assert!(!set("duration", json!(60)));
        assert!(!set("noteCard", json!({"tags":[1.0]})));
        assert_eq!(fs::read_to_string(&path).unwrap(), text);
        assert!(set("isComplete", json!(1)));
        assert!(set("noteCard", json!({"tags":[]})));
    }

    #[test]
    fn a_blank_sidecar_is_damaged_and_an_empty_one_is_not() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.meta.json");
        fs::write(&path, " \n").unwrap();
        assert!(mutate(&path, |_| true).is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), " \n");
        fs::write(&path, "").unwrap();
        assert!(mutate(&path, |_| true).unwrap());
        assert_eq!(read(&path), Some(Sidecar::new()));
    }

    #[cfg(unix)]
    #[test]
    fn a_sidecar_keeps_its_mode() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.meta.json");
        fs::write(&path, "{}").unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        assert!(mutate(&path, |m| m.insert("k".into(), json!(1)).is_none()).unwrap());
        assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    }

    #[test]
    fn concurrent_writers_lose_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("d.meta.json");
        std::thread::scope(|scope| {
            for worker in 0..8 {
                let path = path.clone();
                scope.spawn(move || {
                    for i in 0..25 {
                        mutate(&path, |m| {
                            m.insert(format!("w{worker}_{i}"), json!(i));
                            true
                        })
                        .unwrap();
                    }
                });
            }
        });
        assert_eq!(read(&path).unwrap().len(), 200);
    }

    /// The same table as in Swift's `SidecarWriterTests`.
    #[cfg(any(target_os = "macos", target_os = "ios"))]
    #[test]
    fn swift_and_rust_take_the_same_lock() {
        for (path, number) in [
            ("/Nowhere/Recordings/Wimm_2026.meta.json", 42),
            ("/Nowhere/Записи/Чай.meta.json", 18),
            ("/Nowhere/Мой ёж/Чай и ёлка.meta.json", 29),
            ("/Nowhere/Größe/Café.meta.json", 32),
        ] {
            assert_eq!(stripe(&lock_key(Path::new(path))), number, "{path}");
            let decomposed = file_system_spelling(path.to_string());
            assert_eq!(stripe(&lock_key(Path::new(&decomposed))), number, "{path}");
        }
        assert_eq!(file_system_spelling("й".into()), "и\u{306}");
    }

    #[cfg(unix)]
    #[test]
    fn stripe_matches_the_swift_hash() {
        // FNV-1a 64 of "a" is 0xaf63dc4c8601ec8c.
        assert_eq!(stripe("a"), 0xaf63_dc4c_8601_ec8c % 64);
        assert_eq!(foundation_spelling("/private/var/folders/x"), "/var/folders/x");
        assert_eq!(foundation_spelling("/private/variable"), "/private/variable");
        assert_eq!(foundation_spelling("/Users/me/Library"), "/Users/me/Library");
    }
}
