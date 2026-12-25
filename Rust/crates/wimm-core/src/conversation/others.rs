//! What someone else changed in the workspace while a model worked: a finding, never a reason to undo anything.
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::SystemTime;

/// A pass writes here, and so may the user.
const EXPECTED: [&str; 2] = ["docs/", "secretary/"];

pub(super) struct Before {
    comments: Vec<u8>,
    /// Files that git calls changed or new, with their times. `None` outside a repository.
    changed: Option<BTreeMap<String, Option<SystemTime>>>,
}

impl Before {
    pub(super) fn of(root: &Path) -> Before {
        Before { comments: fs::read(root.join("secretary/threads.jsonl")).unwrap_or_default(), changed: changed(root) }
    }

    /// What was added to the comments since. `None` when they were rewritten.
    pub(super) fn added_comments(&self, root: &Path) -> Option<Vec<u8>> {
        let now = fs::read(root.join("secretary/threads.jsonl")).unwrap_or_default();
        now.strip_prefix(self.comments.as_slice()).map(<[u8]>::to_vec)
    }

    pub(super) fn findings(&self, root: &Path) -> Vec<String> {
        let now = Before::of(root);
        let mut findings = Vec::new();
        if !now.comments.starts_with(&self.comments) {
            findings.push("secretary/threads.jsonl was rewritten, not appended to.".to_string());
        }
        if let (Some(before), Some(now)) = (&self.changed, &now.changed) {
            let touched = now.iter().filter(|(path, at)| before.get(*path) != Some(at)).chain(before.iter().filter(|(path, _)| !now.contains_key(*path)));
            let outside: BTreeSet<&str> = touched.map(|(path, _)| path.as_str()).filter(|path| !EXPECTED.iter().any(|folder| path.starts_with(folder))).collect();
            if !outside.is_empty() {
                findings.push(format!("Changed outside docs/ and secretary/: {}.", Vec::from_iter(outside).join(", ")));
            }
        }
        findings
    }
}

fn changed(root: &Path) -> Option<BTreeMap<String, Option<SystemTime>>> {
    if !root.join(".git").exists() {
        return None;
    }
    let asked = Command::new("/usr/bin/git").arg("-C").arg(root).args(["status", "--porcelain=v1", "-z", "--untracked-files=all"])
        .stdin(Stdio::null()).stderr(Stdio::null()).output().ok()?;
    if !asked.status.success() {
        return None;
    }
    let told = String::from_utf8_lossy(&asked.stdout);
    let mut entries = told.split('\0').filter(|entry| !entry.is_empty());
    let mut paths = BTreeMap::new();
    while let Some(entry) = entries.next() {
        let Some((status, path)) = entry.split_at_checked(3) else { continue };
        // The next entry is the old name.
        if status.contains(['R', 'C']) {
            entries.next();
        }
        paths.insert(path.to_string(), fs::symlink_metadata(root.join(path)).and_then(|file| file.modified()).ok());
    }
    Some(paths)
}
