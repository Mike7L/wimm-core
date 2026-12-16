#![cfg_attr(not(unix), allow(unused))]
#[cfg(unix)]
mod agy;
#[cfg(unix)]
mod herdr;
#[cfg(unix)]
mod journal;
#[cfg(unix)]
mod server;
#[cfg(unix)]
fn main() -> anyhow::Result<()> {
    server::run()
}
#[cfg(not(unix))]
fn main() {
    eprintln!("wimm-worker requires Unix");
    std::process::exit(1);
}
