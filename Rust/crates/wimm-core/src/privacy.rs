//! Private mode: the kill switch the Swift apps keep in the shared defaults
//! suite. While it is on, tools that hand note text to an agent refuse.

use std::process::Command;
use std::sync::Mutex;
use std::time::{Duration, Instant};

pub const PRIVATE_MODE_ENV: &str = "WIMM_PRIVATE_MODE";
const DEFAULTS_SUITE: &str = "group.com.wimm.app";
const DEFAULTS_KEY: &str = "privateMode";

static CACHE: Mutex<Option<(Instant, bool)>> = Mutex::new(None);

/// `WIMM_PRIVATE_MODE=1|0` wins; else the stored switch (Studio's menu).
pub fn is_private() -> bool {
    if let Ok(raw) = std::env::var(PRIVATE_MODE_ENV) {
        let raw = raw.trim().to_lowercase();
        if !raw.is_empty() {
            return matches!(raw.as_str(), "1" | "true" | "yes");
        }
    }
    let mut cache = CACHE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    if let Some((at, value)) = *cache {
        if at.elapsed() < Duration::from_secs(5) {
            return value;
        }
    }
    let value = stored_switch();
    *cache = Some((Instant::now(), value));
    value
}

/// `defaults read group.com.wimm.app privateMode`; a missing key is "off".
/// iOS has no `defaults` to ask, so the switch is unknown here and counts as on:
/// the app checks its own switch before it calls the note ABI.
fn stored_switch() -> bool {
    if cfg!(target_os = "ios") {
        return true;
    }
    if !cfg!(target_os = "macos") {
        return false;
    }
    Command::new("/usr/bin/defaults")
        .args(["read", DEFAULTS_SUITE, DEFAULTS_KEY])
        .output()
        .ok()
        .filter(|output| output.status.success())
        .map(|output| {
            matches!(String::from_utf8_lossy(&output.stdout).trim().to_lowercase().as_str(), "1" | "true" | "yes")
        })
        .unwrap_or(false)
}
