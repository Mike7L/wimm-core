//! Алёна, the voice assistant, once for Studio and the iPhone: what counts as a request, what she is told, what she reads of the
//! user's notes, and the rounds with the model. The apps keep the microphone, the voice, the connection and what an action does.

mod actions;
mod audit;
mod commands;
mod exchange;
mod log;
mod message;
mod ops;
#[cfg(test)]
mod parity;
mod prompt;
mod questions;
mod reader;
mod text;

pub(crate) use exchange::{Alena, Around, Fault};
use serde::Deserialize;

/// Where she is spoken to. The phone keeps nothing of a talk and starts nothing.
#[derive(Clone, Copy, PartialEq, Eq, Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Surface {
    Studio,
    Phone,
}
