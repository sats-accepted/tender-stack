# Spec: specs/architecture.md: VSS, vss-server built with signature auth alone.
{
  lib,
  rustPlatform,
  src,
  version ? "0.1.0-alpha.0-unstable-2026-12-30",
  cargoHash ? "sha256-u1JKU5pyTvUjMoH9TUHonQDCY5kE3nYYPbyrO9pHNYg=",
  homepage ? "https://github.com/amackillop/vss-server",
}:
rustPlatform.buildRustPackage {
  pname = "vss-server";
  inherit version src cargoHash;

  # The default features add JWT auth and PostgreSQL TLS, both through OpenSSL.
  buildNoDefaultFeatures = true;
  buildFeatures = [ "sigs" ];
  cargoBuildFlags = [
    "--package"
    "vss-server"
  ];

  # The workspace's tests need a live PostgreSQL.
  doCheck = false;

  passthru.tender-stack.signatureAuth = true;

  meta = {
    description = "Versioned Storage Service, LDK's remote store for Lightning node state";
    inherit homepage;
    license = with lib.licenses; [
      asl20
      mit
    ];
    mainProgram = "vss-server";
  };
}
