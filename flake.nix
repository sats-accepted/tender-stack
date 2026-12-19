{
  description = "A Lightning service provider's infrastructure, as NixOS modules";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    # Blockstream's new-index on 2026-12-03; it has no releases.
    electrs = {
      url = "github:Blockstream/electrs/a5e1bd6ed265a23e2be7a414ad9cc4d0fedab8d7";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Tag tender-lsp-3, on the fork's wallet-0.3 branch (LDK 0.3).
    ldk-server = {
      url = "github:amackillop/ldk-server/3c4a6569dd5fb0504f607525ecb0805e08a4e168";
      flake = false;
    };
    # Tag tender-lsp-2, the build before ldk-server's.
    ldk-server-previous = {
      url = "github:amackillop/ldk-server/ba5c446e3abdb38ea4bdc68e3c7512ee5becbf4e";
      flake = false;
    };
    # Upstream's main on 2026-12-09; it has no tags.
    ldk-server-upstream = {
      url = "github:lightningdevkit/ldk-server/fa329db4a31e54a00e557387ff362fc06a0043c7";
      flake = false;
    };
    rgs = {
      url = "github:amackillop/rapid-gossip-sync-server/5e9bf584934f6396fb1a7f8ef7b02603e8a3fe9e";
      flake = false;
    };
    vss-server = {
      url = "github:lightningdevkit/vss-server/406370659b56dda44cf7c69faf6a0fb7582a731b";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      electrs,
      ldk-server,
      ldk-server-previous,
      ldk-server-upstream,
      rgs,
      vss-server,
      ...
    }:
    let
      inherit (nixpkgs) lib;
      forAllSystems = lib.genAttrs [ "x86_64-linux" ];
    in
    {
      checks = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          nixFiles = lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.fileFilter (file: file.hasExt "nix") ./.;
          };
        in
        {
          # Builds the patched bitcoind, which flake check alone only evaluates; stock Core refuses its flag.
          bitcoind-mutinynet =
            pkgs.runCommand "bitcoind-mutinynet-patch"
              { nativeBuildInputs = [ self.packages.${system}.bitcoind-mutinynet ]; }
              ''
                export HOME=$TMPDIR
                bitcoind -help | grep -q -- -signetblocktime
                if bitcoind -signet -signetblocktime=30 2> err; then exit 1; fi
                grep -q 'signetblocktime cannot be set without -signetchallenge' err
                if ${
                  lib.getExe' self.packages.${system}.bitcoind "bitcoind"
                } -signet -signetblocktime=30 2> stock; then exit 1; fi
                grep -q 'Error parsing command line arguments: Invalid parameter -signetblocktime=30' stock
                touch $out
              '';

          # Core with its wallet loads none under -disablewallet, and Core without it accepts the flag.
          bitcoind-disablewallet =
            pkgs.runCommand "bitcoind-disablewallet" { nativeBuildInputs = [ pkgs.bitcoind ]; }
              ''
                export HOME=$TMPDIR
                cli() { bitcoin-cli -regtest -datadir="$d" -rpcwait -rpcwaittimeout=60 "$@"; }
                d=$TMPDIR/wallet
                mkdir "$d"
                bitcoind -regtest -datadir="$d" -listen=0 -printtoconsole=0 &
                cli createwallet w > /dev/null
                cli stop
                wait
                bitcoind -regtest -datadir="$d" -listen=0 -printtoconsole=0 -disablewallet -wallet=w &
                cli getblockcount
                if cli listwallets 2> err; then exit 1; fi
                grep -q 'error code: -32601' err
                grep -q 'Method not found' err
                cli stop
                wait
                grep -q 'Parameter interaction: -disablewallet -> ignoring -wallet=w' "$d/regtest/debug.log"
                grep -q 'Wallet disabled!' "$d/regtest/debug.log"
                d=$TMPDIR/stock
                mkdir "$d"
                ${
                  lib.getExe' self.packages.${system}.bitcoind "bitcoind"
                } -regtest -datadir="$d" -listen=0 -printtoconsole=0 -disablewallet &
                cli getblockcount
                cli stop
                wait
                grep -q 'No wallet support compiled in!' "$d/regtest/debug.log"
                touch $out
              '';

          bitcoind = pkgs.testers.runNixOSTest (
            import ./tests/bitcoind.nix { module = self.nixosModules.bitcoind; }
          );

          # A database written under one RocksDB may fail late under another.
          blockstream-electrs =
            pkgs.runCommand "blockstream-electrs-rocksdb"
              {
                nativeBuildInputs = [
                  pkgs.binutils
                  self.packages.${system}.blockstream-electrs
                ];
              }
              ''
                crate=$(grep -A1 -x 'name = "librocksdb-sys"' ${electrs}/Cargo.lock | sed -n 's/^version = ".*+\(.*\)"$/\1/p')
                readelf -d "$(command -v electrs)" > dynamic
                grep -q 'NEEDED.*\[librocksdb\.so\.' dynamic
                libs=$(grep -o '/nix/store/[^]:]*-rocksdb-[^]:/]*/lib' dynamic)
                [ "$(echo "$libs" | wc -l)" -eq 1 ]
                header=$(dirname "$libs")/include/rocksdb/version.h
                linked=$(for part in MAJOR MINOR PATCH; do sed -n "s/^#define ROCKSDB_$part \([0-9]*\)$/\1/p" "$header"; done | paste -sd.)
                echo "crate $crate, linked $linked"
                [ -n "$crate" ]
                [ "$crate" = "$linked" ]
                touch $out
              '';

          esplora-assertions = import ./tests/esplora-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.esplora;
          };

          esplora-regtest = pkgs.testers.runNixOSTest (
            import ./tests/esplora-regtest.nix { module = self.nixosModules.esplora; }
          );

          # Checks that nixpkgs' Fulcrum speaks the protocol range spec 03 requires.
          fulcrum =
            pkgs.runCommand "fulcrum-protocol" { nativeBuildInputs = [ self.packages.${system}.fulcrum ]; }
              ''
                Fulcrum --version > version
                grep -qx 'Fulcrum 2.1.4 (Release)' version
                grep -qx 'Protocol: version min: 1.4, version max: 1.6' version
                touch $out
              '';

          # Builds LDK Server from the tag; the LSPS2 feature makes its service section mandatory.
          ldk-server =
            pkgs.runCommand "ldk-server-lsps2"
              {
                nativeBuildInputs = [ self.packages.${system}.ldk-server ];
                config = pkgs.writeText "ldk-server.toml" ''
                  [node]
                  network = "regtest"
                  [bitcoind]
                  rpc_address = "127.0.0.1:18443"
                  rpc_user = "user"
                  rpc_password = "password"
                '';
              }
              ''
                ldk-server --version | grep -qx 'ldk-server 0.1.0 (${ldk-server.rev})'
                ldk-server-cli --version | grep -qx 'ldk-server-cli 0.1.0 (${ldk-server.rev})'
                if ldk-server $config 2> err; then exit 1; else status=$?; fi
                [ "$status" -eq 255 ]
                grep -qx 'Invalid configuration: `liquidity.lsps2_service` must be defined in config if enabling `experimental-lsps2-support` feature.' err
                touch $out
              '';

          # Builds upstream LDK Server without LSPS2: it parses an LSPS2 section and ignores it, and refuses the fork's splice keys.
          ldk-server-upstream =
            let
              base = ''
                [node]
                network = "regtest"
                [bitcoind]
                rpc_address = "127.0.0.1:1"
                rpc_user = "user"
                rpc_password = "password"
              '';
              lsps2 = base + ''
                [liquidity.lsps2_service]
                advertise_service = false
                channel_opening_fee_ppm = 10000
                channel_over_provisioning_ppm = 1000000
                min_channel_opening_fee_msat = 0
                min_channel_lifetime = 4320
                max_client_to_self_delay = 1440
                min_payment_size_msat = 1010102
                max_payment_size_msat = 250000000
                client_trusts_lsp = false
                disable_client_reserve = true
              '';
            in
            pkgs.runCommand "ldk-server-upstream"
              {
                nativeBuildInputs = [ self.packages.${system}.ldk-server-upstream ];
                plain = pkgs.writeText "plain.toml" base;
                ignored = pkgs.writeText "lsps2.toml" lsps2;
                splice = pkgs.writeText "splice.toml" (
                  lsps2
                  + ''
                    existing_client_buys = "splice_or_fail"
                  ''
                );
              }
              ''
                ldk-server --version | grep -qx 'ldk-server 0.1.0 (${ldk-server-upstream.rev})'
                ldk-server-cli --version | grep -qx 'ldk-server-cli 0.1.0 (${ldk-server-upstream.rev})'
                # Without a storage dir_path, the node's state goes to ~/.ldk-server (ldk-server/src/main.rs:75).
                export HOME=$TMPDIR
                cd $TMPDIR
                for config in $plain $ignored; do
                  rm -rf .ldk-server
                  if ldk-server $config 2> err; then exit 1; else status=$?; fi
                  [ "$status" -eq 255 ]
                  grep -q 'Failed to build LDK Node: Failed to determine the current chain tip on first startup' err
                done
                if ldk-server $splice 2> err; then exit 1; else status=$?; fi
                [ "$status" -eq 255 ]
                grep -q 'unknown field `existing_client_buys`' err
                touch $out
              '';

          ldk-server-regtest = pkgs.testers.runNixOSTest (
            import ./tests/ldk-server.nix { module = self.nixosModules.ldk-server; }
          );

          ldk-server-lsps2 = pkgs.testers.runNixOSTest (
            import ./tests/ldk-server-lsps2.nix {
              module = self.nixosModules.ldk-server;
              package = self.packages.${system}.ldk-server;
            }
          );

          ldk-server-upstream-regtest = pkgs.testers.runNixOSTest (
            import ./tests/ldk-server-upstream.nix {
              module = self.nixosModules.ldk-server;
              package = self.packages.${system}.ldk-server-upstream;
            }
          );

          ldk-server-upgrade = pkgs.testers.runNixOSTest (
            import ./tests/ldk-server-upgrade.nix {
              module = self.nixosModules.ldk-server;
              package = self.packages.${system}.ldk-server;
              # The module writes tender-lsp-3's splice keys, which tender-lsp-2 refuses, so this build declares none.
              previous = pkgs.callPackage ./nix/ldk-server/package.nix {
                src = ldk-server-previous;
                version = "0.1.0-unstable-2026-12-05";
                cargoHash = "sha256-bvldLUL/CC/AuNl+x6ciYkEDcvnxywnKu8lZiFtCvuw=";
                homepage = "https://github.com/amackillop/ldk-server";
                lsps2Service = true;
                lsps2Splice = false;
              };
            }
          );

          ldk-server-assertions = import ./tests/ldk-server-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.ldk-server;
          };

          ldk-server-lan = pkgs.testers.runNixOSTest (
            import ./tests/ldk-server-lan.nix { module = self.nixosModules.ldk-server; }
          );

          # Builds RGS; an unknown network is its first panic, before any connection.
          rapid-gossip-sync-server =
            pkgs.runCommand "rapid-gossip-sync-server-network"
              { nativeBuildInputs = [ self.packages.${system}.rapid-gossip-sync-server ]; }
              ''
                if RAPID_GOSSIP_SYNC_SERVER_NETWORK=bogus rapid-gossip-sync-server 2> err; then exit 1; else status=$?; fi
                [ "$status" -eq 134 ]
                grep -q 'Invalid network' err
                touch $out
              '';

          bitcoind-assertions = import ./tests/bitcoind-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.bitcoind;
          };

          bitcoind-lan = pkgs.testers.runNixOSTest (
            import ./tests/bitcoind-lan.nix { module = self.nixosModules.bitcoind; }
          );

          fulcrum-assertions = import ./tests/fulcrum-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.fulcrum;
          };

          fulcrum-lan = pkgs.testers.runNixOSTest (
            import ./tests/fulcrum-lan.nix { module = self.nixosModules.fulcrum; }
          );

          fulcrum-mainnet = pkgs.testers.runNixOSTest (
            import ./tests/fulcrum-mainnet.nix { module = self.nixosModules.fulcrum; }
          );

          fulcrum-regtest = pkgs.testers.runNixOSTest (
            import ./tests/fulcrum-regtest.nix { module = self.nixosModules.fulcrum; }
          );

          rgs = pkgs.testers.runNixOSTest (import ./tests/rgs.nix { module = self.nixosModules.rgs; });

          regtest = pkgs.testers.runNixOSTest (
            import ./tests/regtest.nix { module = self.nixosModules.regtest; }
          );

          # Without booting a guest: the forwards for an offset, and the offsets refused.
          regtest-vm-ports =
            pkgs.runCommand "regtest-vm-ports" { nativeBuildInputs = [ self.packages.${system}.regtest-vm ]; }
              ''
                regtest-vm ports --offset 1000 > ports
                grep -qx 'bitcoind_rpc 18443 19443' ports
                grep -qx 'ssh 22 19022' ports
                [ "$(wc -l < ports)" -eq 9 ]
                if regtest-vm ports --offset 15000 2> err; then exit 1; fi
                grep -qx 'regtest-vm: --offset 15000 puts bitcoind_rpc on port 33443, outside 1024-32767' err
                if regtest-vm up --offset x 2> err; then exit 1; fi
                grep -qx 'regtest-vm: --offset takes an integer, not x' err
                if regtest-vm up --offset 010 2> err; then exit 1; fi
                grep -qx 'regtest-vm: --offset takes an integer, not 010' err
                if regtest-vm up --timeout x 2> err; then exit 1; fi
                grep -qx 'regtest-vm: --timeout takes a positive number of seconds, not x' err
                touch $out
              '';

          regtest-assertions = import ./tests/regtest-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.regtest;
          };

          rgs-assertions = import ./tests/rgs-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.rgs;
            vss = self.nixosModules.vss-server;
          };

          rgs-lan = pkgs.testers.runNixOSTest (
            import ./tests/rgs-lan.nix { module = self.nixosModules.rgs; }
          );

          vss-server = pkgs.testers.runNixOSTest (
            import ./tests/vss-server.nix { module = self.nixosModules.vss-server; }
          );

          vss-server-backup = pkgs.testers.runNixOSTest (
            import ./tests/vss-server-backup.nix { module = self.nixosModules.vss-server; }
          );

          vss-server-assertions = import ./tests/vss-server-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.vss-server;
          };

          vss-server-lan = pkgs.testers.runNixOSTest (
            import ./tests/vss-server-lan.nix { module = self.nixosModules.vss-server; }
          );

          nix-style =
            pkgs.runCommand "nix-style"
              {
                nativeBuildInputs = [
                  pkgs.deadnix
                  pkgs.nixfmt
                  pkgs.statix
                ];
              }
              ''
                cd ${nixFiles}
                find . -name '*.nix' -exec nixfmt --check {} +
                statix check .
                deadnix --fail .
                touch $out
              '';

          repo-hygiene = pkgs.runCommand "repo-hygiene" { } ''
            cd ${self}
            status=0
            # stdenv's setup.sh sets nullglob, so an unmatched glob drops out.
            files=(nix/*/module.nix nix/*/package.nix tests/*.nix)
            if [ ''${#files[@]} -eq 0 ]; then
              echo "no module, package or test file to check for its spec header"
              status=1
            fi
            for f in "''${files[@]}"; do
              n=$(head -n 1 "$f" | sed -nE 's/^# Spec ([0-9]{2}): .+/\1/p')
              set -- specs/"$n"-*.md
              if [ -z "$n" ]; then
                echo "$f: first line does not name its spec as '# Spec NN: ...'"
                status=1
              elif [ ! -e "$1" ]; then
                echo "$f: names spec $n, but there is no specs/$n-*.md"
                status=1
              fi
            done
            # Each pattern is written so that it doesn't match its own line.
            # grep exits 1 on no match and 2 on an error, which must fail the build.
            keys=$(grep -rlE 'BEGIN ([A-Z0-9]+ )*PRIVATE KEY|A[G]E-SECRET-KEY-1' .) || [ $? -eq 1 ]
            if [ -n "$keys" ]; then
              echo "$keys"
              echo "the files above hold a private key in plaintext"
              status=1
            fi
            homes=$(grep -rl '/[h]ome/' .) || [ $? -eq 1 ]
            if [ -n "$homes" ]; then
              echo "$homes"
              echo "the files above hold a home path"
              status=1
            fi
            links=$(find . -type l -lname '*/[h]ome/*')
            if [ -n "$links" ]; then
              echo "$links"
              echo "the symlinks above point into a home directory"
              status=1
            fi
            [ "$status" -eq 0 ]
            touch $out
          '';
        }
      );

      nixosModules = {
        bitcoind = {
          _file = ./nix/bitcoind/module.nix;
          # Imported by nixosModules.fulcrum too, so a host importing both loads it once.
          key = toString ./nix/bitcoind/module.nix;
          imports = [ (import ./nix/bitcoind/module.nix self.packages) ];
        };

        esplora = {
          _file = ./nix/esplora/module.nix;
          imports = [
            self.nixosModules.bitcoind
            (import ./nix/esplora/module.nix self.packages)
          ];
        };

        fulcrum = {
          _file = ./nix/fulcrum/module.nix;
          imports = [
            self.nixosModules.bitcoind
            (import ./nix/fulcrum/module.nix self.packages)
          ];
        };

        ldk-server = {
          _file = ./nix/ldk-server/module.nix;
          imports = [
            self.nixosModules.bitcoind
            (import ./nix/ldk-server/module.nix self.packages)
          ];
        };

        rgs = {
          _file = ./nix/rgs/module.nix;
          imports = [
            self.nixosModules.bitcoind
            (import ./nix/rgs/module.nix self.packages)
          ];
        };

        regtest = {
          _file = ./nix/regtest/module.nix;
          imports = [
            self.nixosModules.esplora
            self.nixosModules.ldk-server
            self.nixosModules.rgs
            self.nixosModules.vss-server
            ./nix/regtest/module.nix
          ];
        };

        vss-server = {
          _file = ./nix/vss-server/module.nix;
          imports = [ (import ./nix/vss-server/module.nix self.packages) ];
        };
      };

      packages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          # Spec 02: stock Core, for mainnet.
          bitcoind = (pkgs.bitcoind.override { withWallet = false; }).overrideAttrs (
            finalAttrs: old: {
              passthru = old.passthru // {
                lsp.noWallet = import ./nix/bitcoind/no-wallet.nix lib finalAttrs.cmakeFlags;
              };
            }
          );
          bitcoind-mutinynet = pkgs.callPackage ./nix/bitcoind/package.nix { };
          # 13 parallel tests/electrum.rs bitcoinds saturate disk fsyncs past corepc-client's 60 s RPC timeout.
          blockstream-electrs = electrs.packages.${system}.bin.overrideAttrs {
            RUST_TEST_THREADS = "2";
          };
          inherit (pkgs) fulcrum;
          ldk-server = pkgs.callPackage ./nix/ldk-server/package.nix {
            src = ldk-server;
            version = "0.1.0-unstable-2026-12-15";
            cargoHash = "sha256-plrq3f7noN/X41qrutSu3THVh/S3nypN5DeEg0rxP64=";
            homepage = "https://github.com/amackillop/ldk-server";
            lsps2Service = true;
            lsps2Splice = true;
          };
          ldk-server-upstream = pkgs.callPackage ./nix/ldk-server/package.nix {
            src = ldk-server-upstream;
            version = "0.1.0-unstable-2026-12-09";
            cargoHash = "sha256-zfVhj7L85DWvzjzStNGHxEabQpLYhwL+fLWCBxXNczQ=";
            homepage = "https://github.com/lightningdevkit/ldk-server";
            lsps2Service = false;
            lsps2Splice = false;
          };
          rapid-gossip-sync-server = pkgs.callPackage ./nix/rgs/package.nix { src = rgs; };
          regtest-vm = pkgs.writeShellApplication {
            name = "regtest-vm";
            runtimeInputs = [
              pkgs.coreutils
              pkgs.iproute2
              pkgs.openssh
              pkgs.util-linux
            ];
            text = ''
              vm=${
                (nixpkgs.lib.nixosSystem {
                  inherit system;
                  modules = [
                    self.nixosModules.regtest
                    ./nix/regtest/vm.nix
                  ];
                }).config.system.build.vm
              }/bin/run-regtest-vm
            ''
            + builtins.readFile ./nix/regtest/launcher.sh;
          };
          vss-server = pkgs.callPackage ./nix/vss-server/package.nix { src = vss-server; };
        }
      );

      devShells = forAllSystems (system: {
        default = nixpkgs.legacyPackages.${system}.mkShell {
          packages = with nixpkgs.legacyPackages.${system}; [
            deadnix
            just
            nixfmt
            statix
          ];
          shellHook = ''
            git config core.hooksPath .githooks
          '';
        };
      });
    };
}
