# Spec 04: RGS, lightningdevkit/rapid-gossip-sync-server with the v2 reference-timestamp fix.
{
  lib,
  rustPlatform,
  src,
}:
rustPlatform.buildRustPackage {
  pname = "rapid-gossip-sync-server";
  version = "0.1.0-unstable-2026-10-06";
  inherit src;

  cargoHash = "sha256-HiHbxGOXbx43Ek3l8Umwb874Iof0GcjZUnNO6pHsKos=";

  # Upstream's tests need a live PostgreSQL.
  doCheck = false;

  meta = {
    description = "Rapid Gossip Sync server, compact Lightning network graph snapshots for LDK clients";
    homepage = "https://github.com/lightningdevkit/rapid-gossip-sync-server";
    license = with lib.licenses; [
      asl20
      mit
    ];
    mainProgram = "rapid-gossip-sync-server";
  };
}
