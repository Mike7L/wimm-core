#![cfg_attr(not(unix), allow(unused))]
#[cfg(unix)]
mod agy;
#[cfg(unix)]
mod herdr;
#[cfg(unix)]
mod journal;
#[cfg(target_os = "macos")]
mod mirror;
#[cfg(unix)]
mod server;
#[cfg(unix)]
fn main() -> anyhow::Result<()> {
    if let Some(result) = mirror_pass() {
        return result;
    }
    server::run()
}
/// `wimm-worker mirror`: one delivery pass to one mirror, for Studio.
#[cfg(target_os = "macos")]
fn mirror_pass() -> Option<anyhow::Result<()>> {
    std::env::args_os().nth(1).is_some_and(|a| a == "mirror").then(mirror::run)
}
#[cfg(all(unix, not(target_os = "macos")))]
fn mirror_pass() -> Option<anyhow::Result<()>> {
    None
}
#[cfg(not(unix))]
fn main() {
    eprintln!("wimm-worker requires Unix");
    std::process::exit(1);
}
