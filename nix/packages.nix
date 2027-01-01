{ crane, sources }:
pkgs:
let
  craneLib = crane.mkLib pkgs;
in
{
  # specs/architecture.md: stock Core, for mainnet.
  bitcoind = (pkgs.bitcoind.override { withWallet = false; }).overrideAttrs (
    finalAttrs: old: {
      passthru = old.passthru // {
        tender-stack.noWallet = import ./bitcoind/no-wallet.nix pkgs.lib finalAttrs.cmakeFlags;
      };
    }
  );
  # Explicit bitcoind keeps prev.callPackage from resolving bitcoind from final in overlays.
  bitcoind-mutinynet = pkgs.callPackage ./bitcoind/package.nix {
    inherit (pkgs) bitcoind;
  };
  # 13 parallel tests/electrum.rs bitcoinds saturate disk fsyncs past corepc-client's 60 s RPC timeout.
  blockstream-electrs =
    sources.electrs.packages.${pkgs.stdenv.hostPlatform.system}.bin.overrideAttrs
      {
        RUST_TEST_THREADS = "2";
      };
  inherit (pkgs) fulcrum;
  tender-stack = pkgs.callPackage ./cli/package.nix { inherit craneLib; };
  ldk-server = pkgs.callPackage ./ldk-server/package.nix {
    src = sources.ldk-server;
    version = "0.1.0-unstable-2026-12-31";
    cargoHash = "sha256-11aoHCvco3APc3b0PM/WgsKk/3FEiiceBGbPTlpYsmo=";
    homepage = "https://github.com/amackillop/ldk-server";
    lsps2Service = true;
    lsps2Splice = true;
    lsps2FundingCoins = true;
    lsps2RequireToken = true;
    stateGeneration = 6;
  };
  ldk-server-upstream = pkgs.callPackage ./ldk-server/package.nix {
    src = sources.ldk-server-upstream;
    version = "0.1.0-unstable-2026-12-09";
    cargoHash = "sha256-zfVhj7L85DWvzjzStNGHxEabQpLYhwL+fLWCBxXNczQ=";
    homepage = "https://github.com/lightningdevkit/ldk-server";
    lsps2Service = false;
    lsps2Splice = false;
    lsps2FundingCoins = false;
    lsps2RequireToken = false;
    stateGeneration = 0;
  };
  rapid-gossip-sync-server = pkgs.callPackage ./rgs/package.nix { src = sources.rgs; };
  vss-server = pkgs.callPackage ./vss-server/package.nix { src = sources.vss-server; };
}
