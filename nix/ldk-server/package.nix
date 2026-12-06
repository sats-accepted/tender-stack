# Spec 05: the LSP's node, LDK Server from our fork, with LSPS2 service support.
{
  lib,
  rustPlatform,
  pkg-config,
  openssl,
  src,
}:
rustPlatform.buildRustPackage {
  pname = "ldk-server";
  version = "0.1.0-unstable-2026-12-05";
  inherit src;

  cargoHash = "sha256-bvldLUL/CC/AuNl+x6ciYkEDcvnxywnKu8lZiFtCvuw=";

  cargoBuildFlags = [
    "--package"
    "ldk-server"
    "--package"
    "ldk-server-cli"
  ];
  cargoTestFlags = [
    "--package"
    "ldk-server"
    "--package"
    "ldk-server-cli"
  ];
  buildFeatures = [ "ldk-server/experimental-lsps2-support" ];

  nativeBuildInputs = [ pkg-config ];
  buildInputs = [ openssl ];

  # build.rs falls back to it outside a git checkout; it ends up in `--version`.
  env.GIT_HASH = src.rev;

  meta = {
    description = "LDK Server, a Lightning node daemon on LDK Node, here serving LSPS2";
    homepage = "https://github.com/amackillop/ldk-server";
    license = with lib.licenses; [
      asl20
      mit
    ];
    mainProgram = "ldk-server";
  };
}
