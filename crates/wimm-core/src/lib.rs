//! Wimm core in Rust: the on-disk note library (same layout as the Swift apps),
//! microphone capture into AAC/ADTS, literal recall and an MCP server over it.

pub mod audio;
pub mod identity;
pub mod library;
pub mod markdown;
pub mod mcp;
pub mod privacy;
pub mod recall;
pub mod recorder;
pub mod sidecar;
pub mod store;
pub mod transcribe;

pub use identity::RecordingIdentity;
pub use library::{load_note, Index, Library, Note, NoteHead, NoteKind};
pub use recorder::{FinishedRecording, InputDevice, LiveMode, Recorder, Recording};
pub use transcribe::LiveTranscriber;
pub use store::Store;
