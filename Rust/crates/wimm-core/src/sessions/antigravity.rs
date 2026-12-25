//! Antigravity: an SQLite file whose steps are protobuf messages without a published schema. Only the fields known
//! from real chats are read: a step of type 14 is the user's (its text is 19.2), one of type 15 the agent's (20.1),
//! and 5.1.1 is the time in seconds.

#[cfg(target_os = "macos")]
pub(super) use macos::read;

/// There is none on this system.
#[cfg(not(target_os = "macos"))]
pub(super) fn read(_: &std::path::Path, _: &mut super::Talk) -> Result<bool, String> {
    Err("Antigravity is not on this system".into())
}

#[cfg(target_os = "macos")]
mod macos {
    use std::ffi::{c_char, c_int, c_void, CString};
    use std::os::unix::ffi::OsStrExt;
    use std::path::Path;
    use std::ptr;

    use chrono::DateTime;

    use crate::letters::{swift_trim, without_bom};
    use crate::session_store::file_address;
    use crate::sessions::{Step, Talk, SECRETARY};

    #[link(name = "sqlite3")]
    extern "C" {
        fn sqlite3_open_v2(file: *const c_char, db: *mut *mut c_void, flags: c_int, vfs: *const c_char) -> c_int;
        fn sqlite3_close(db: *mut c_void) -> c_int;
        fn sqlite3_busy_timeout(db: *mut c_void, ms: c_int) -> c_int;
        fn sqlite3_prepare_v2(
            db: *mut c_void, sql: *const c_char, bytes: c_int, statement: *mut *mut c_void, tail: *mut *const c_char,
        ) -> c_int;
        fn sqlite3_step(statement: *mut c_void) -> c_int;
        fn sqlite3_finalize(statement: *mut c_void) -> c_int;
        fn sqlite3_column_int(statement: *mut c_void, column: c_int) -> c_int;
        fn sqlite3_column_blob(statement: *mut c_void, column: c_int) -> *const c_void;
        fn sqlite3_column_bytes(statement: *mut c_void, column: c_int) -> c_int;
    }

    const OK: c_int = 0;
    const ERROR: c_int = 1;
    const NOT_A_DATABASE: c_int = 26;
    const ROW: c_int = 100;
    const DONE: c_int = 101;
    const READ_ONLY: c_int = 0x1;
    const BY_ADDRESS: c_int = 0x40;
    const STEPS: &std::ffi::CStr = c"SELECT step_type, step_payload FROM steps WHERE step_type IN (14, 15) ORDER BY idx";

    struct Steps {
        db: *mut c_void,
        statement: *mut c_void,
    }

    impl Drop for Steps {
        fn drop(&mut self) {
            // SAFETY: both come from `open` or are null, which SQLite takes.
            unsafe {
                sqlite3_finalize(self.statement);
                sqlite3_close(self.db);
            }
        }
    }

    impl Steps {
        fn open(address: &CString, flags: c_int) -> Result<Steps, c_int> {
            let mut steps = Steps { db: ptr::null_mut(), statement: ptr::null_mut() };
            // SAFETY: the strings live through the calls; a handle that failed is closed by `drop`.
            unsafe {
                let code = sqlite3_open_v2(address.as_ptr(), &mut steps.db, flags, ptr::null());
                if code != OK {
                    return Err(code);
                }
                sqlite3_busy_timeout(steps.db, 1000);
                match sqlite3_prepare_v2(steps.db, STEPS.as_ptr(), -1, &mut steps.statement, ptr::null_mut()) {
                    OK if !steps.statement.is_null() => Ok(steps),
                    code => Err(code),
                }
            }
        }

        /// The type and the bytes of the next step.
        fn next(&mut self) -> Result<Option<(c_int, Vec<u8>)>, c_int> {
            // SAFETY: the statement is prepared; its bytes are copied before the next step frees them.
            unsafe {
                match sqlite3_step(self.statement) {
                    ROW => {}
                    DONE => return Ok(None),
                    code => return Err(code),
                }
                let bytes = sqlite3_column_blob(self.statement, 1).cast::<u8>();
                let count = usize::try_from(sqlite3_column_bytes(self.statement, 1)).unwrap_or(0);
                let payload = if bytes.is_null() { Vec::new() } else { std::slice::from_raw_parts(bytes, count).to_vec() };
                Ok(Some((sqlite3_column_int(self.statement, 0), payload)))
            }
        }
    }

    pub(in crate::sessions) fn read(log: &Path, talk: &mut Talk) -> Result<bool, String> {
        let unreadable = |code: c_int| format!("the database could not be read (SQLite {code})");
        let path = CString::new(log.as_os_str().as_bytes()).map_err(|_| "the database has no usable name")?;
        // A database that was closed cleanly has lost the file that readers share, and cannot be opened read-only
        // unless SQLite is told that nobody writes to it.
        let still = CString::new(format!("{}?immutable=1", file_address(&log.to_string_lossy()))).map_err(|_| "the database has no usable name")?;
        let mut steps = match Steps::open(&path, READ_ONLY).or_else(|_| Steps::open(&still, READ_ONLY | BY_ADDRESS)) {
            Ok(steps) => steps,
            // No such table, or no database at all: there is no chat in it.
            Err(ERROR | NOT_A_DATABASE) => return Ok(false),
            Err(code) => return Err(unreadable(code)),
        };
        while let Some((kind, payload)) = steps.next().map_err(unreadable)? {
            let fields = Fields::of(&payload);
            let is_user = kind == 14;
            let text = if is_user { fields.message(19).and_then(|said| said.text(2)) } else { fields.message(20).and_then(|said| said.text(1)) };
            let Some(text) = text.map(swift_trim) else { continue };
            if format!("{text}/").contains(SECRETARY) {
                return Ok(false);
            }
            let seconds = fields.message(5).and_then(|time| time.message(1)).and_then(|time| time.number(1));
            let date = seconds.filter(|seconds| *seconds > 0).and_then(|seconds| DateTime::from_timestamp(seconds.try_into().ok()?, 0));
            if talk.say(is_user, text, date) == Step::NoChat {
                return Ok(false);
            }
        }
        Ok(true)
    }

    enum Field<'a> {
        Number(u64),
        Bytes(&'a [u8]),
    }

    /// The fields of a protobuf message as far as it can be read. The first of a number counts.
    #[derive(Default)]
    struct Fields<'a>(Vec<(u64, Field<'a>)>);

    impl<'a> Fields<'a> {
        fn of(mut bytes: &'a [u8]) -> Fields<'a> {
            let mut fields = Fields::default();
            while let Some(key) = number(&mut bytes) {
                let field = match key & 7 {
                    0 => number(&mut bytes).map(Field::Number),
                    2 => number(&mut bytes).and_then(|length| usize::try_from(length).ok()).and_then(|length| {
                        let (field, rest) = bytes.split_at_checked(length)?;
                        bytes = rest;
                        Some(Field::Bytes(field))
                    }),
                    kind @ (1 | 5) => {
                        bytes = bytes.get(if kind == 1 { 8 } else { 4 }..).unwrap_or_default();
                        continue;
                    }
                    _ => None,
                };
                let Some(field) = field else { break };
                fields.0.push((key >> 3, field));
            }
            fields
        }

        fn bytes(&self, wanted: u64) -> Option<&'a [u8]> {
            self.0.iter().find_map(|(number, field)| match field {
                Field::Bytes(bytes) if *number == wanted => Some(*bytes),
                _ => None,
            })
        }

        fn message(&self, wanted: u64) -> Option<Fields<'a>> {
            self.bytes(wanted).map(Fields::of)
        }

        fn text(&self, wanted: u64) -> Option<&'a str> {
            std::str::from_utf8(self.bytes(wanted)?).ok().map(without_bom)
        }

        fn number(&self, wanted: u64) -> Option<u64> {
            self.0.iter().find_map(|(number, field)| match field {
                Field::Number(value) if *number == wanted => Some(*value),
                _ => None,
            })
        }
    }

    fn number(bytes: &mut &[u8]) -> Option<u64> {
        let mut value = 0;
        for shift in (0..64).step_by(7) {
            let (byte, rest) = bytes.split_first()?;
            *bytes = rest;
            value |= u64::from(byte & 0x7F) << shift;
            if *byte < 0x80 {
                return Some(value);
            }
        }
        None
    }
}
