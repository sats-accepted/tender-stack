{ lockedPackages, mkPackages }:
{
  key = "tender-stack#packages-option";
  _file = ./packages-option.nix;
  imports = [
    (
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        inherit (lib) mkOption types;
      in
      {
        options.services.tender-stack = {
          useVersionLockedPkgs = mkOption {
            type = types.bool;
            default = true;
            description = "Default each service's `package` to this flake's pinned packages (`packages.<system>`) rather than building from the host's `pkgs`. Two exceptions always apply: `blockstream-electrs` still comes from this flake's `electrs` input so its crate and linked RocksDB stay matched, and runtime helpers (`postgresql_18`, `nginx`, `pgbackrest`, `coreutils`, `openssl`, `iproute2`, `util-linux`, `jq`, and regtest's `bitcoind`, `socat`, and `curl`) always follow the host's `pkgs`.";
          };

          internal.packages = mkOption {
            # lazyAttrsOf avoids forcing bitcoind-mutinynet's Core 32.1 assert when mutinynet is unused.
            type = types.lazyAttrsOf types.package;
            internal = true;
            readOnly = true;
            default =
              if config.services.tender-stack.useVersionLockedPkgs then
                lockedPackages.${pkgs.stdenv.hostPlatform.system}
              else
                mkPackages pkgs;
            description = "Resolved default packages for `services.tender-stack` modules.";
          };
        };
      }
    )
  ];
}
