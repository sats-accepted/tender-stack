# Spec: specs/architecture.md: VSS, vss-server built with signature auth alone.
{
  lib,
  rustPlatform,
  src,
}:
rustPlatform.buildRustPackage {
  pname = "vss-server";
  version = "0.1.0-alpha.0-unstable-2026-10-14";
  inherit src;

  cargoHash = "sha256-RAXVVZa1xYjHC7aRyjl/Xbg/GNbHfJN6HZmLiuL0m+c=";

  # The default features add JWT auth and PostgreSQL TLS, both through OpenSSL.
  buildNoDefaultFeatures = true;
  buildFeatures = [ "sigs" ];
  cargoBuildFlags = [
    "--package"
    "vss-server"
  ];

  # The workspace's tests need a live PostgreSQL.
  doCheck = false;

  passthru.lsp.signatureAuth = true;

  meta = {
    description = "Versioned Storage Service, LDK's remote store for Lightning node state";
    homepage = "https://github.com/lightningdevkit/vss-server";
    license = with lib.licenses; [
      asl20
      mit
    ];
    mainProgram = "vss-server";
  };
}
