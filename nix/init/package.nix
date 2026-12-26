# Spec 11: lsp-init, which writes a deployment's lsp.toml.
{ rustPlatform }:
rustPlatform.buildRustPackage {
  pname = "lsp-init";
  version = "0.1.0";
  src = ../../tools/lsp-init;
  cargoLock.lockFile = ../../tools/lsp-init/Cargo.lock;
  meta.mainProgram = "lsp-init";
}
