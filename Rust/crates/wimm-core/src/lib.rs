//! Wimm core in Rust: the on-disk note library (same layout as the Swift apps),
//! microphone capture into AAC/ADTS or Ogg Opus, literal recall and an MCP server over it.

#[cfg(any(target_os = "macos", target_os = "ios"))]
pub mod apply;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod archive;
#[cfg(target_os = "macos")]
pub mod audio;
#[cfg(windows)]
#[path = "audio_windows.rs"]
pub mod audio;
pub mod changes;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod citation_links;
#[cfg(any(target_os = "macos", target_os = "ios"))]
#[cfg_attr(target_os = "ios", allow(dead_code))]
mod comments;
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub mod conversation;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod device_logs;
pub mod document;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod earlier_passes;
pub mod evidence;
pub mod fingerprint;
pub mod helper;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod health;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod history;
#[cfg(target_os = "macos")]
pub mod holds;
pub mod identity;
mod letters;
pub mod library;
pub mod markdown;
pub mod marking;
pub mod marks;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod masking;
pub mod mcp;
pub mod model;
#[cfg(target_os = "macos")]
pub mod mirror;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod note_change;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod note_edit;
pub mod ogg;
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub mod open_items;
pub mod outbox;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod packet;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod packet_page;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod phone;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod phone_copy;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod phone_create;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod phone_document;
pub mod pictures;
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub mod prepare;
pub mod privacy;
pub mod recall;
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub mod reconcile;
#[cfg(any(target_os = "macos", windows))]
pub mod recorder;
pub mod registry;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod registry_edit;
pub mod receipts;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod reply;
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub mod reply_check;
pub mod retranscription;
pub mod review;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod review_queue;
mod runs;
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub mod section_round;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod sent_packet;
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub mod session;
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub mod session_read;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod session_store;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod share_import;
pub mod sidecar;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod splice;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod status_lines;
pub mod store;
pub mod trash;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod trash_files;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod studio;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod sync;
#[cfg(any(target_os = "macos", windows))]
pub mod transcribe;
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub mod waiting;
#[cfg(any(target_os = "macos", target_os = "ios"))]
#[cfg_attr(target_os = "ios", allow(dead_code))]
mod workspace;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod workspace_archive;
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub mod workspace_transfer;

pub use identity::RecordingIdentity;
pub use library::{awaits_transcript, load_note, Index, Library, Note, NoteHead, NoteKind};
#[cfg(any(target_os = "macos", windows))]
pub use recorder::{FinishedRecording, InputDevice, LiveMode, RecordFormat, Recorder, Recording};
pub use store::Store;
#[cfg(any(target_os = "macos", windows))]
pub use transcribe::LiveTranscriber;
