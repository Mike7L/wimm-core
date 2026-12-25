//! What an outside agent reads of a session: `export/` in its run's folder. The session itself never reads it.
use std::collections::HashSet;
use std::fs;
use std::io;
use std::path::PathBuf;

use serde_json::{json, Value};

use super::stages::Stages;
use super::{list, text, Session, CONTEXT_BYTES, RESPONSE_SCHEMA};
use crate::masking::masked;
use crate::packet_page::previews;
use crate::receipts::digest;
use crate::registry_edit::pretty;
use crate::sidecar::write_atomically;

const PAGE: &str = "packet-001.md";

/// What the exported files do not have yet.
#[derive(Clone, Copy, PartialEq)]
pub(super) enum New<'a> {
    Everything,
    Note(&'a str),
    Blocks,
}

impl Session {
    fn exported(&self) -> PathBuf {
        self.folder().join("export")
    }

    /// Writes the packet's files and returns what they are.
    pub(super) fn export(&self, new: New, stages: &mut Stages) -> Result<Value, String> {
        let folder = self.exported();
        let failed = |error: io::Error| format!("The packet's files could not be written ({error}).");
        let write = |name: &str, content: &str| write_atomically(&folder.join(name), content.as_bytes(), None).map_err(failed);
        fs::create_dir_all(folder.join("sources")).map_err(failed)?;
        let mut files = vec![("input.json".to_string(), masked(&self.input_text()))];
        if new == New::Everything {
            files.push(("policy.md".into(), self.policy()));
            files.push(("response.schema.json".into(), RESPONSE_SCHEMA.trim_end().into()));
        }
        let sources = list(&self.input, "sources");
        for source in sources.iter().filter(|source| new == New::Everything || new == New::Note(text(source, "source"))) {
            files.push((format!("sources/{}.txt", text(source, "source")), masked(text(source, "full_text"))));
        }
        let previews = previews(&self.input);
        if !sources.is_empty() && !previews.is_empty() {
            files.push(("oversize-previews.md".into(), masked(&previews)));
        }
        for (name, content) in &files {
            write(name, content)?;
        }
        // It shows the whole packet, so every change is a change of it.
        write(PAGE, &masked(&self.page(&self.policy(), false)))?;
        // Earlier builds divided a packet into pages.
        for entry in fs::read_dir(&folder).map_err(failed)? {
            let name = entry.map_err(failed)?.file_name().to_string_lossy().into_owned();
            if name.starts_with("packet-") && name.ends_with(".md") && name != PAGE {
                fs::remove_file(folder.join(name)).map_err(failed)?;
            }
        }
        let manifest = self.manifest();
        write("manifest.json", &pretty(&manifest, 0))?;
        stages.count("export_files_written", files.len() + 1);
        stages.count("packet_pages_written", 1);
        Ok(manifest)
    }

    pub(super) fn manifest(&self) -> Value {
        let (state, input, lists) = (&self.state, &self.input, self.left_out());
        let path = |name: &str| self.exported().join(name);
        let bytes: usize = list(input, "sources").iter().map(|source| text(source, "full_text").len()).sum();
        let ids = |name: &str| list(input, name).iter().filter_map(|row| row["source"].as_str()).map(String::from).collect::<Vec<_>>();
        let mut manifest = json!({
            "run_id":state.id(), "phase":state.phase(), "source_budget_bytes":state.get::<i64>("sourceLimit"),
            "source_text_bytes":bytes, "source_count":list(input, "sources").len(), "source_ids":ids("sources"),
            "input_bytes":state.bytes("input").len(), "session_journals_waiting":lists["session_journals_waiting"].as_i64().unwrap_or(0),
            "oversize_previews":ids("oversize_previews"), "host_queues":self.host_queues(), "response_format":2,
            "dry_run_only":self.is_packet_only(), "policy_bytes":self.policy().len(), "document_read_bytes":self.read_bytes(),
            "document_read_budget_bytes":state.get::<usize>("documentReadBudget").unwrap_or(CONTEXT_BYTES),
            "solo_large_source":input["solo_large_source"] == true, "document_sha256":digest(state.bytes("documentData")),
            "input":path("input.json"), "policy":path("policy.md"), "schema":path("response.schema.json"), "sources":path("sources"),
            "manifest":path("manifest.json"), "read_order":[path(PAGE)],
        });
        for name in super::LEFT_OUT {
            manifest[name] = json!(list(&lists, name));
        }
        manifest
    }

    /// How many notes stayed out of the packet, by what they wait for.
    pub(super) fn host_queues(&self) -> Value {
        let lists = self.left_out();
        let count = |name: &str| list(&lists, name).len();
        json!({
            "waiting_for_text":count("no_text_sources"), "waiting_for_viewing":count("viewing_sources"),
            "skipped":count("skipped_sources"), "unfinished":count("unfinished_sources"),
        })
    }

    /// The blocks the packet has.
    pub(super) fn supplied(&self) -> HashSet<String> {
        list(&self.input, "document_blocks").iter().map(|block| text(block, "id").to_string()).collect()
    }
}
