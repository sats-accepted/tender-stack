//! Spec: specs/deployment-and-bootstrap.md: a directory for one unit test, removed when dropped.

use std::fs;
use std::path::{Path, PathBuf};

pub struct TestDir(PathBuf);

impl TestDir {
    pub fn new(name: &str) -> Self {
        let dir = std::env::temp_dir().join(format!(
            "tender-stack-init-unit-{name}-{}",
            std::process::id()
        ));
        fs::create_dir(&dir).expect("a new directory");
        Self(dir)
    }

    pub fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TestDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
