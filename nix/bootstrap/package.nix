# Spec 12: lsp-bootstrap, which takes a booted deployment to local readiness.
{ rustPlatform }:
rustPlatform.buildRustPackage {
  pname = "lsp-bootstrap";
  version = "0.1.0";
  src = ../../tools;
  cargoLock.lockFile = ../../tools/Cargo.lock;
  cargoBuildFlags = [
    "-p"
    "lsp-bootstrap"
  ];
  cargoTestFlags = [
    "-p"
    "lsp-core"
    "-p"
    "lsp-bootstrap"
  ];
  meta.mainProgram = "lsp-bootstrap";
}
