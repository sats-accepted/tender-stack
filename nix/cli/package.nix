# Spec: specs/deployment-and-bootstrap.md: tender-stack, one command over status, init and bootstrap.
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
      ../../tools/tender-stack/tests/fake-tool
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
      pname = "tender-stack";
      version = "0.1.0";
      src = craneLib.cleanCargoSource ../../tools;
    }
  );
in
craneLib.buildPackage (
  commonArgs
  // {
    pname = "tender-stack";
    version = "0.1.0";
    inherit src cargoArtifacts;
    cargoExtraArgs = "--locked";
    cargoBuildExtraArgs = "-p tender-stack";
    cargoTestExtraArgs = "--workspace";
    env.TENDER_STACK_TEMPLATE_DIR = "${../../templates/default}";
    env.TENDER_STACK_SKILL_PATH = "${../../skills/deploy-tender-stack/SKILL.md}";
    nativeBuildInputs = [ makeWrapper ];
    nativeCheckInputs = [ gitMinimal ];
    postInstall = ''
      wrapProgram $out/bin/tender-stack --prefix PATH : ${lib.makeBinPath [ gitMinimal ]}
    '';
    passthru = {
      inherit cargoArtifacts cargoVendorDir src;
    };
    meta.mainProgram = "tender-stack";
  }
)
