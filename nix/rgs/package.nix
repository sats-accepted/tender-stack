# Spec: specs/architecture.md: RGS, lightningdevkit/rapid-gossip-sync-server with the v2 reference-timestamp, cached-graph restart, rename-aside swap, dual-endpoint snapshot pruning, configurable interval/v1/symlink, and optional UTXO spentness check fixes.
{
  lib,
  rustPlatform,
  src,
}:
rustPlatform.buildRustPackage {
  pname = "rapid-gossip-sync-server";
  version = "0.1.0-unstable-2027-01-02";
  inherit src;

  cargoHash = "sha256-ubDxTwbReFQ1MKOcEcO9QKQkWDNjROgdVGltwwLhZY0=";

  # PG-dependent tests in src/tests/mod.rs stay excluded; these six unit modules are pure.
  doCheck = true;
  cargoTestFlags = [ "--lib" ];
  checkFlags = [
    "tracking::"
    "pruning::"
    "pruning_store::"
    "snapshot::"
    "snapshot_config::"
    "utxo_check::"
  ];

  passthru.tender-stack = {
    snapshotPruning = true;
    dualEndpoints = true;
    configurableInterval = true;
    utxoSpentnessCheck = true;
  };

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
