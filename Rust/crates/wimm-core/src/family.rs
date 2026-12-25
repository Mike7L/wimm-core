//! What the families of operations behind `studio.rs` have in common: how a request is read, and why one is refused.

use serde::de::DeserializeOwned;
use serde::Deserialize;
use serde_json::{Map, Value};

use crate::library::SnapshotError;
use crate::sidecar::Refusal;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Fault {
    PrivateMode,
    Invalid,
    UnknownOp,
    UnknownSnapshot,
    UnknownView,
    LibraryMissing,
    LibraryUnreadable,
    Note(Refusal),
}

impl From<SnapshotError> for Fault {
    fn from(error: SnapshotError) -> Fault {
        match error {
            SnapshotError::Missing => Fault::LibraryMissing,
            SnapshotError::Unreadable => Fault::LibraryUnreadable,
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Nothing {}

pub(crate) fn fields<T: DeserializeOwned>(request: Map<String, Value>) -> Result<T, Fault> {
    serde_json::from_value(Value::Object(request)).map_err(|_| Fault::Invalid)
}

/// Only a stated `false` lets `op` through, if it is one of those that give out words of notes.
pub(crate) fn ask_about_private_mode(op: &str, with_text: &[&str], request: &mut Map<String, Value>) -> Result<(), Fault> {
    if with_text.contains(&op) && request.remove("private") != Some(Value::Bool(false)) {
        return Err(Fault::PrivateMode);
    }
    Ok(())
}
