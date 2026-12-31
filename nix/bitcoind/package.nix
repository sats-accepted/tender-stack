# Spec: specs/architecture.md: bitcoind, the build that follows mutinynet.
{
  bitcoind,
  fetchpatch,
  lib,
}:
assert lib.assertMsg (bitcoind.version == "32.1")
  "nixpkgs moved bitcoind to ${bitcoind.version}: port signet-block-time onto v${bitcoind.version} in the fork, then update this fetchpatch.";
(bitcoind.override { withWallet = false; }).overrideAttrs (
  finalAttrs: old: {
    pname = "bitcoind-mutinynet";

    patches = old.patches or [ ] ++ [
      (fetchpatch {
        name = "signet-block-time.patch";
        url = "https://github.com/amackillop/bitcoin/commit/98946bed9e20b860f89aef39133563d1d863bfc4.patch";
        hash = "sha256-iN5ItZGWITgFKaznLCoolWEVKsydqeaKHIJ+F5eOeSc=";
      })
    ];

    # nixpkgs' test runs its bitcoind module against stock Core.
    passthru = old.passthru // {
      tests = { };
      tender-stack = {
        signetBlockTime = true;
        noWallet = import ./no-wallet.nix lib finalAttrs.cmakeFlags;
      };
    };

    meta = removeAttrs old.meta [ "maintainers" ] // {
      description = "Bitcoin Core with -signetblocktime, which mutinynet requires";
      mainProgram = "bitcoind";
    };
  }
)
