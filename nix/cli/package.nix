# Spec: specs/deployment-and-bootstrap.md: lsp, one command over status, init and bootstrap.
{
  lib,
  craneLib,
  gitMinimal,
  makeWrapper,
}:
let
  src = lib.fileset.toSource {
    root = ../../tools;
    fileset = lib.fileset.unions [
      (craneLib.fileset.commonCargoSources ../../tools)
      ../../tools/lsp/tests/fake-tool
    ];
  };
  cargoVendorDir = craneLib.vendorCargoDeps { cargoLock = ../../tools/Cargo.lock; };
  commonArgs = {
    strictDeps = true;
    inherit cargoVendorDir;
  };
  cargoArtifacts = craneLib.buildDepsOnly (
    commonArgs
    // {
      pname = "lsp";
      version = "0.1.0";
      src = craneLib.cleanCargoSource ../../tools;
    }
  );
in
craneLib.buildPackage (
  commonArgs
  // {
    pname = "lsp";
    version = "0.1.0";
    inherit src cargoArtifacts;
    cargoExtraArgs = "--locked";
    cargoBuildExtraArgs = "-p lsp";
    cargoTestExtraArgs = "--workspace";
    env.LSP_TEMPLATE_DIR = "${../../templates/default}";
    env.LSP_SKILL_PATH = "${../../skills/deploy-lsp/SKILL.md}";
    nativeBuildInputs = [ makeWrapper ];
    nativeCheckInputs = [ gitMinimal ];
    postInstall = ''
      wrapProgram $out/bin/lsp --prefix PATH : ${lib.makeBinPath [ gitMinimal ]}
    '';
    passthru = {
      inherit cargoArtifacts cargoVendorDir src;
    };
    meta.mainProgram = "lsp";
  }
)
