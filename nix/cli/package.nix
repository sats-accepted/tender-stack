# Spec 11: lsp, one command over the tools of specs 10 to 12.
{
  lib,
  rustPlatform,
  gitMinimal,
  makeWrapper,
}:
rustPlatform.buildRustPackage {
  pname = "lsp";
  version = "0.1.0";
  src = ../../tools;
  cargoLock.lockFile = ../../tools/Cargo.lock;
  cargoBuildFlags = [
    "-p"
    "lsp"
  ];
  cargoTestFlags = [ "--workspace" ];
  env.LSP_TEMPLATE_DIR = "${../../templates/default}";
  env.LSP_SKILL_PATH = "${../../skills/deploy-lsp/SKILL.md}";
  nativeBuildInputs = [ makeWrapper ];
  nativeCheckInputs = [ gitMinimal ];
  postInstall = ''
    wrapProgram $out/bin/lsp --prefix PATH : ${lib.makeBinPath [ gitMinimal ]}
  '';
  meta.mainProgram = "lsp";
}
