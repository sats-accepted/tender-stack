# Spec 11: lsp-init, which writes a deployment's lsp.toml and repository.
{
  lib,
  rustPlatform,
  gitMinimal,
  makeWrapper,
}:
rustPlatform.buildRustPackage {
  pname = "lsp-init";
  version = "0.1.0";
  src = ../../tools;
  cargoLock.lockFile = ../../tools/Cargo.lock;
  cargoBuildFlags = [
    "-p"
    "lsp-init"
  ];
  cargoTestFlags = [
    "-p"
    "lsp-core"
    "-p"
    "lsp-init"
  ];
  env.LSP_TEMPLATE_DIR = "${../../templates/default}";
  env.LSP_SKILL_PATH = "${../../skills/deploy-lsp/SKILL.md}";
  nativeBuildInputs = [ makeWrapper ];
  nativeCheckInputs = [ gitMinimal ];
  postInstall = ''
    wrapProgram $out/bin/lsp-init --prefix PATH : ${lib.makeBinPath [ gitMinimal ]}
  '';
  meta.mainProgram = "lsp-init";
}
