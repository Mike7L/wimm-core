//! Private mode: the kill switch the Swift apps keep in the shared defaults
//! suite. While it is on, tools that hand note text to an agent refuse.

use std::process::Command;
use std::sync::Mutex;
use std::time::{Duration, Instant};

pub const PRIVATE_MODE_ENV: &str = "WIMM_PRIVATE_MODE";
/// Names another defaults suite, as in Swift (`SharedUserDefaults`).
pub const SUITE_ENV: &str = "WIMM_DEFAULTS_SUITE";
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

/// `defaults read <suite> privateMode`. A switch that was never set is off, and one that the
/// system keeps from this process looks the same, here as in Swift. iOS has no `defaults` to ask,
/// so the switch is unknown here and counts as on: the app checks its own switch before it calls
/// the note ABI.
fn stored_switch() -> bool {
    if cfg!(target_os = "ios") {
        return true;
    }
    if !cfg!(target_os = "macos") {
        return false;
    }
    let suite = suite(std::env::var(SUITE_ENV).ok());
    let output = Command::new("/usr/bin/defaults").args(["read", &suite, DEFAULTS_KEY]).output();
    output.map_or(true, |output| output.status.success() && is_on(&String::from_utf8_lossy(&output.stdout)))
}

/// The suite the Swift apps and CLI use: another one for tests and invented libraries.
fn suite(named: Option<String>) -> String {
    let named = named.map(|name| name.trim().to_string()).filter(|name| !name.is_empty());
    named.unwrap_or_else(|| DEFAULTS_SUITE.to_string())
}

fn is_on(answer: &str) -> bool {
    !matches!(answer.trim().to_lowercase().as_str(), "" | "0" | "false" | "no")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_suite_can_be_named() {
        assert_eq!(suite(Some(" wimm.tests ".into())), "wimm.tests");
        for unnamed in [None, Some(String::new()), Some("  ".into())] {
            assert_eq!(suite(unnamed), DEFAULTS_SUITE);
        }
    }

    #[test]
    fn answers_of_the_switch() {
        for (answer, on) in [("1\n", true), ("YES", true), ("2", true), ("0\n", false), ("NO", false), ("", false)] {
            assert_eq!(is_on(answer), on, "{answer:?}");
        }
    }
}
