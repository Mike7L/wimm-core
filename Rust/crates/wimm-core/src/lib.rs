//! Wimm core in Rust: the on-disk note library (same layout as the Swift apps),
//! microphone capture into AAC/ADTS or Ogg Opus, literal recall and an MCP server over it.

#[cfg(target_os = "macos")]
pub mod audio;
pub mod identity;
pub mod library;
pub mod markdown;
pub mod mcp;
pub mod ogg;
pub mod outbox;
pub mod privacy;
pub mod recall;
#[cfg(target_os = "macos")]
pub mod recorder;
pub mod sidecar;
pub mod store;
pub mod trash;
#[cfg(target_os = "macos")]
mod studio;
#[cfg(target_os = "macos")]
pub mod transcribe;

pub use identity::RecordingIdentity;
pub use library::{load_note, Index, Library, Note, NoteHead, NoteKind};
#[cfg(target_os = "macos")]
pub use recorder::{FinishedRecording, InputDevice, LiveMode, RecordFormat, Recorder, Recording};
pub use store::Store;
#[cfg(target_os = "macos")]
pub use transcribe::LiveTranscriber;
