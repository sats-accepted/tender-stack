# Spec: specs/ldk-server-fork.md: the node, LDK Server built from a pinned source, with or without LSPS2 service.
{
  lib,
  rustPlatform,
  pkg-config,
  aws-lc,
  openssl,
  sqlite,
  src,
  version,
  cargoHash,
  homepage,
  # Built with `experimental-lsps2-support`, which then requires `[liquidity.lsps2_service]`.
  lsps2Service,
  # The source takes the fork's splice keys in `[liquidity.lsps2_service]`.
  lsps2Splice,
  # The source serves `GetFundingCoins`, `SplitUtxos`, and `[wallet.utxo_split]`.
  lsps2FundingCoins ? false,
  # The source takes `LDK_SERVER_LSPS2_REQUIRE_TOKEN` for LSPS2 authentication.
  lsps2RequireToken ? false,
  # Monotonic state generation for fork builds (0 for upstream); checked by the runtime downgrade guard.
  stateGeneration ? 0,
}:
assert lib.assertMsg (
  lsps2Splice -> lsps2Service
) "ldk-server: lsps2Splice needs lsps2Service, whose section carries the splice keys.";
assert lib.assertMsg (
  lsps2RequireToken -> lsps2Service
) "ldk-server: lsps2RequireToken needs lsps2Service, which reads LDK_SERVER_LSPS2_REQUIRE_TOKEN.";
assert lib.assertMsg
  (builtins.isInt stateGeneration && stateGeneration >= 0 && stateGeneration <= 999999999)
  "ldk-server: stateGeneration (${builtins.toJSON stateGeneration}) must be an integer between 0 and 999999999.";
assert lib.assertMsg (lsps2Service -> stateGeneration > 0)
  "ldk-server: lsps2Service builds must declare a positive stateGeneration (e.g. 6 for tender-lsp-6-coins-2, matching the fork's monotonic state generation).";
assert lib.assertMsg (!lsps2Service -> stateGeneration == 0)
  "ldk-server: non-LSPS2 upstream builds must declare stateGeneration = 0 (got ${toString stateGeneration}); if this is a fork build, also set lsps2Service = true.";
rustPlatform.buildRustPackage {
  pname = "ldk-server";
  inherit version src cargoHash;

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
  buildFeatures = lib.optional lsps2Service "ldk-server/experimental-lsps2-support";

  nativeBuildInputs = [ pkg-config ];
  buildInputs = [
    aws-lc
    openssl
    sqlite
  ];

  # build.rs falls back to it outside a git checkout; it ends up in `--version`.
  env.GIT_HASH = src.rev;

  passthru.tender-stack = {
    inherit
      lsps2Service
      lsps2Splice
      lsps2FundingCoins
      lsps2RequireToken
      stateGeneration
      ;
  };

  meta = {
    description =
      "LDK Server, a Lightning node daemon on LDK Node"
      + lib.optionalString lsps2Service ", here serving LSPS2";
    inherit homepage;
    license = with lib.licenses; [
      asl20
      mit
    ];
    mainProgram = "ldk-server";
  };
}
