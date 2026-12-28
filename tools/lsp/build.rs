//! Spec: specs/deployment-and-bootstrap.md: where `lsp skill`'s text is read from at build time.

use std::env;

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-env-changed=LSP_SKILL_PATH");
    // The package sets the variable: its source holds tools/ alone.
    let path = env::var("LSP_SKILL_PATH").unwrap_or_else(|_| {
        let manifest = env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR");
        format!("{manifest}/../../skills/deploy-lsp/SKILL.md")
    });
    println!("cargo:rerun-if-changed={path}");
    println!("cargo:rustc-env=LSP_SKILL_PATH={path}");
}
