//! Wimm core in Rust: the on-disk note library (same layout as the Swift apps),
//! microphone capture into AAC/ADTS or Ogg Opus, literal recall and an MCP server over it.

#[cfg(any(target_os = "macos", target_os = "ios"))]
mod agents_ops;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod alena;
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub mod apply;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod archive;
#[cfg(target_os = "macos")]
pub mod audio;
#[cfg(windows)]
#[path = "audio_windows.rs"]
pub mod audio;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod catch_up;
pub mod changes;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod citation_links;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod cloud_transcript;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod comment_place;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod comment_store;
#[cfg(any(target_os = "macos", target_os = "ios"))]
#[cfg_attr(target_os = "ios", allow(dead_code))]
mod comments;
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub mod conversation;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod costs;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod device_logs;
pub mod document;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod document_blocks;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod document_changes;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod document_ops;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod document_write;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod earlier_passes;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod evening;
pub mod evidence;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod family;
pub mod fingerprint;
pub mod helper;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod health;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod history;
#[cfg(target_os = "macos")]
pub mod holds;
pub mod identity;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod inbox;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod journals_ops;
mod letters;
pub mod library;
#[cfg(all(test, target_os = "macos"))]
mod library_parity;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod library_view;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod lost_media;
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
mod money_ops;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod note_change;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod note_edit;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod note_lookup;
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
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod prices;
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
#[cfg(all(test, target_os = "macos"))]
mod rest_parity;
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
mod sessions;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod share_import;
pub mod sidecar;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod speaker_turns;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod splice;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod stats;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod status_lines;
pub mod store;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod transcript_audit;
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
mod view;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod view_ops;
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
