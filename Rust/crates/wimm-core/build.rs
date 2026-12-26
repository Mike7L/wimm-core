//! Names the code that the library is read with. What `library_view/kept.rs` leaves on the disk is good only for the
//! code that wrote it, and no version number has to be raised by hand.

use std::fs;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::path::{Path, PathBuf};

fn files(folder: &Path, found: &mut Vec<PathBuf>) {
    for entry in fs::read_dir(folder).unwrap().flatten() {
        let path = entry.path();
        if path.is_dir() {
            files(&path, found);
        } else if path.extension().is_some_and(|end| end == "rs") {
            found.push(path);
        }
    }
}

fn main() {
    let mut read = vec![PathBuf::from("../../Cargo.lock")];
    files(Path::new("src"), &mut read);
    read.sort();
    let mut code = DefaultHasher::new();
    for path in &read {
        // Without the lock file the crate is built on its own.
        (path.to_string_lossy(), fs::read(path).unwrap_or_default()).hash(&mut code);
    }
    println!("cargo:rustc-env=WIMM_CORE_CODE={:016x}", code.finish());
    println!("cargo:rerun-if-changed=src");
    println!("cargo:rerun-if-changed=../../Cargo.lock");
}
