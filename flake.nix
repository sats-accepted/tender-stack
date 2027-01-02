{
  description = "A Lightning service provider's infrastructure, as NixOS modules";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    crane.url = "github:ipetkov/crane/79fd63528501446749c09f08cad486a58c7d173e";
    # Blockstream's new-index on 2026-12-03; it has no releases.
    electrs = {
      url = "github:Blockstream/electrs/a5e1bd6ed265a23e2be7a414ad9cc4d0fedab8d7";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Tag tender-lsp-6-coins-2, on the fork's wallet-0.3 branch (LDK 0.3).
    ldk-server = {
      url = "github:amackillop/ldk-server/31df35ad49462be37d36a9d680483cd2a7fcbb25";
      flake = false;
    };
    # Tag tender-lsp-3, the last rollback-journal build, for the WAL upgrade and compat tests.
    ldk-server-previous = {
      url = "github:amackillop/ldk-server/3c4a6569dd5fb0504f607525ecb0805e08a4e168";
      flake = false;
    };
    # Upstream's main on 2026-12-09; it has no tags.
    ldk-server-upstream = {
      url = "github:lightningdevkit/ldk-server/fa329db4a31e54a00e557387ff362fc06a0043c7";
      flake = false;
    };
    rgs = {
      url = "github:amackillop/rapid-gossip-sync-server/9fbacc122c33f764f1bb82bc4bf71853fd700b69";
      flake = false;
    };
    # Fork branch wallet-lease, adding store leases, write fencing, and HTTP/TCP keep-alive.
    vss-server = {
      url = "github:amackillop/vss-server/6b123c1731d263234bcd2325cd462823bf235a19";
      flake = false;
    };
    # Upstream commit before wallet-lease, for the schema upgrade and downgrade test.
    vss-server-previous = {
      url = "github:lightningdevkit/vss-server/406370659b56dda44cf7c69faf6a0fb7582a731b";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      crane,
      electrs,
      ldk-server,
      ldk-server-previous,
      ldk-server-upstream,
      rgs,
      vss-server,
      vss-server-previous,
      ...
    }:
    let
      inherit (nixpkgs) lib;
      forAllSystems = lib.genAttrs [
        "x86_64-linux"
        "aarch64-linux"
      ];
      mkPackages = import ./nix/packages.nix {
        inherit crane;
        sources = {
          inherit
            electrs
            ldk-server
            ldk-server-upstream
            rgs
            vss-server
            ;
        };
      };
      packagesOption = import ./nix/packages-option.nix {
        lockedPackages = self.packages;
        inherit mkPackages;
      };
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
          address-tests = import ./checks/address-tests.nix { inherit pkgs; };

          cargo-audit-eval = import ./checks/cargo-audit-eval.nix {
            inherit pkgs;
            lockfiles = {
              electrs = "${electrs}/Cargo.lock";
              ldk-server = "${ldk-server}/Cargo.lock";
              ldk-server-upstream = "${ldk-server-upstream}/Cargo.lock";
              rgs = "${rgs}/Cargo.lock";
              tools = ./tools/Cargo.lock;
              vss-server = "${vss-server}/Cargo.lock";
            };
          };

          commit-msg-hook = import ./checks/commit-msg-hook.nix { inherit pkgs; };

          metrics-assertions = import ./tests/metrics-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.metrics;
          };

          # Builds the patched bitcoind, which flake check alone only evaluates; stock Core refuses its flag.
          bitcoind-mutinynet =
            pkgs.runCommand "bitcoind-mutinynet-patch"
              { nativeBuildInputs = [ self.packages.${system}.bitcoind-mutinynet ]; }
              ''
                export HOME=$TMPDIR
                bitcoind -help > help
                grep -q -- -signetblocktime help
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

          deployment-assertions = import ./tests/deployment-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.deployment;
          };

          esplora-assertions = import ./tests/esplora-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.esplora;
          };

          flake-assertions = import ./checks/flake-assertions.nix {
            inherit self nixpkgs pkgs;
          };

          shellcheck-services = import ./checks/shellcheck-services.nix {
            inherit self pkgs;
          };

          # Checks that nixpkgs' Fulcrum speaks the protocol range specs/upstream-evidence.md records.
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

          ldk-server-assertions = import ./tests/ldk-server-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.ldk-server;
          };

          # Builds RGS; bad pruning, snapshot, or UTXO-check env exits 1 before any connection, and an unknown network panics first otherwise.
          rapid-gossip-sync-server =
            pkgs.runCommand "rapid-gossip-sync-server-network"
              { nativeBuildInputs = [ self.packages.${system}.rapid-gossip-sync-server ]; }
              ''
                if RAPID_GOSSIP_SYNC_SERVER_NETWORK=bogus rapid-gossip-sync-server 2> err; then exit 1; else status=$?; fi
                [ "$status" -eq 134 ]
                grep -q 'Invalid network' err
                if RAPID_GOSSIP_SYNC_SERVER_PRUNE_MAX_CHANNELS=0 rapid-gossip-sync-server 2> prune-err; then exit 1; else status=$?; fi
                [ "$status" -eq 1 ]
                grep -q 'RAPID_GOSSIP_SYNC_SERVER_PRUNE_MAX_CHANNELS must be at least 1' prune-err
                if RAPID_GOSSIP_SYNC_SERVER_SNAPSHOT_INTERVAL=3600 rapid-gossip-sync-server 2> snap-err; then exit 1; else status=$?; fi
                [ "$status" -eq 1 ]
                grep -q 'RAPID_GOSSIP_SYNC_SERVER_SNAPSHOT_INTERVAL (3600) must be a multiple of RAPID_GOSSIP_SYNC_SERVER_SYMLINK_GRANULARITY_INTERVAL (10800)' snap-err
                if RAPID_GOSSIP_SYNC_SERVER_UTXO_EXCLUSION_DELAY_BLOCKS=0 rapid-gossip-sync-server 2> utxo-err; then exit 1; else status=$?; fi
                [ "$status" -eq 1 ]
                grep -q 'RAPID_GOSSIP_SYNC_SERVER_UTXO_EXCLUSION_DELAY_BLOCKS must be at least 1' utxo-err
                touch $out
              '';

          bitcoind-assertions = import ./tests/bitcoind-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.bitcoind;
          };

          fulcrum-assertions = import ./tests/fulcrum-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.fulcrum;
          };

          regtest-vm-ports =
            pkgs.runCommand "regtest-vm-ports"
              {
                nativeBuildInputs = [
                  self.packages.${system}.regtest-vm
                  pkgs.iproute2
                  pkgs.openssh
                  pkgs.util-linux
                ];
              }
              ''
                regtest-vm ports --offset 1000 > ports
                grep -qx 'bitcoind_rpc 18443 127.0.0.1 19443' ports
                grep -qx 'esplora 3002 127.0.0.1 4002' ports
                grep -qx 'lsp_p2p 19735 127.0.0.1 20735' ports
                grep -qx 'rgs 18011 127.0.0.1 19011' ports
                grep -qx 'vss 8080 127.0.0.1 9080' ports
                grep -qx 'ssh 22 127.0.0.1 19022' ports
                [ "$(wc -l < ports)" -eq 9 ]

                regtest-vm ports --offset 1000 --client-bind 192.0.2.10 > lan-ports
                grep -qx 'bitcoind_rpc 18443 127.0.0.1 19443' lan-ports
                grep -qx 'esplora 3002 192.0.2.10 4002' lan-ports
                grep -qx 'lsp_p2p 19735 192.0.2.10 20735' lan-ports
                grep -qx 'lsp_grpc 13537 127.0.0.1 14537' lan-ports
                grep -qx 'payer_p2p 29735 127.0.0.1 30735' lan-ports
                grep -qx 'payer_grpc 23537 127.0.0.1 24537' lan-ports
                grep -qx 'rgs 18011 192.0.2.10 19011' lan-ports
                grep -qx 'vss 8080 192.0.2.10 9080' lan-ports
                grep -qx 'ssh 22 127.0.0.1 19022' lan-ports
                [ "$(wc -l < lan-ports)" -eq 9 ]

                regtest-vm ports --offset 1000 --client-bind 127.0.0.1 > loopback-ports
                cmp -s ports loopback-ports

                if regtest-vm ports --offset 15000 2> err; then exit 1; fi
                grep -qx 'regtest-vm: --offset 15000 puts bitcoind_rpc on port 33443, outside 1024-32767' err
                if regtest-vm up --offset x 2> err; then exit 1; fi
                grep -qx 'regtest-vm: --offset takes an integer, not x' err
                if regtest-vm up --offset 010 2> err; then exit 1; fi
                grep -qx 'regtest-vm: --offset takes an integer, not 010' err
                if regtest-vm up --timeout x 2> err; then exit 1; fi
                grep -qx 'regtest-vm: --timeout takes a positive number of seconds, not x' err
                for cmd in up ports; do
                  if regtest-vm "$cmd" --client-bind 0.0.0.0 2> err; then exit 1; fi
                  grep -qx 'regtest-vm: --client-bind refuses 0.0.0.0: name a specific interface address' err
                  for bad in localhost not-an-ip ::1 192.0.2.256 010.0.0.1 192.0.2.10/24 192.0.2.10,x; do
                    if regtest-vm "$cmd" --client-bind "$bad" 2> err; then exit 1; fi
                    grep -qx "regtest-vm: --client-bind takes an IPv4 address, not $bad" err
                  done
                done

                cat > stub-vm <<'EOF'
                #!${pkgs.runtimeShell}
                set -euo pipefail
                if [ -e "$NIX_DISK_IMAGE" ]; then
                  echo "kept" > "$REGTEST_EXPORT/disk-state"
                else
                  echo "fresh" > "$REGTEST_EXPORT/disk-state"
                  echo "sentinel-disk" > "$NIX_DISK_IMAGE"
                fi
                printf '%s\n' "$QEMU_NET_OPTS" > "$REGTEST_EXPORT/net"
                mkdir -p "$REGTEST_EXPORT/lsp" "$REGTEST_EXPORT/payer"
                echo "03lsp" > "$REGTEST_EXPORT/lsp/node-id"
                echo "02payer" > "$REGTEST_EXPORT/payer/node-id"
                echo "1" > "$REGTEST_EXPORT/ready"
                exec sleep 30
                EOF
                chmod +x stub-vm
                cat > stub-launcher <<EOF
                #!${pkgs.runtimeShell}
                set -euo pipefail
                vm="$PWD/stub-vm"
                EOF
                cat ${./nix/regtest/launcher.sh} >> stub-launcher
                chmod +x stub-launcher

                default_env=$(./stub-launcher up --dir "$PWD/state-default" --offset 1000)
                kill "$(cat "$PWD/state-default/pid")" 2>/dev/null || true
                grep -qx 'hostfwd=tcp:127.0.0.1:19443-:18443,hostfwd=tcp:127.0.0.1:4002-:3002,hostfwd=tcp:127.0.0.1:20735-:19735,hostfwd=tcp:127.0.0.1:14537-:13537,hostfwd=tcp:127.0.0.1:30735-:29735,hostfwd=tcp:127.0.0.1:24537-:23537,hostfwd=tcp:127.0.0.1:19011-:18011,hostfwd=tcp:127.0.0.1:9080-:8080,hostfwd=tcp:127.0.0.1:19022-:22' "$PWD/state-default/export/net"
                grep -qx 'export REGTEST_BITCOIND_RPC=127.0.0.1:19443' "$default_env"
                grep -qx 'export REGTEST_ESPLORA_URL=http://127.0.0.1:4002' "$default_env"
                grep -qx 'export REGTEST_RGS_URL=http://127.0.0.1:19011/snapshot/v2' "$default_env"
                grep -qx 'export REGTEST_VSS_URL=http://127.0.0.1:9080/vss' "$default_env"
                grep -qx 'export REGTEST_LSP_P2P=127.0.0.1:20735' "$default_env"
                grep -qx 'export REGTEST_LSP_GRPC=127.0.0.1:14537' "$default_env"
                grep -qx 'export REGTEST_PAYER_P2P=127.0.0.1:30735' "$default_env"
                grep -qx 'export REGTEST_PAYER_GRPC=127.0.0.1:24537' "$default_env"

                env_file=$(./stub-launcher up --dir "$PWD/state" --offset 1000 --client-bind 192.0.2.10)
                kill "$(cat "$PWD/state/pid")" 2>/dev/null || true
                grep -qx 'hostfwd=tcp:127.0.0.1:19443-:18443,hostfwd=tcp:192.0.2.10:4002-:3002,hostfwd=tcp:192.0.2.10:20735-:19735,hostfwd=tcp:127.0.0.1:14537-:13537,hostfwd=tcp:127.0.0.1:30735-:29735,hostfwd=tcp:127.0.0.1:24537-:23537,hostfwd=tcp:192.0.2.10:19011-:18011,hostfwd=tcp:192.0.2.10:9080-:8080,hostfwd=tcp:127.0.0.1:19022-:22' "$PWD/state/export/net"
                grep -qx 'export REGTEST_BITCOIND_RPC=127.0.0.1:19443' "$env_file"
                grep -qx 'export REGTEST_ESPLORA_URL=http://192.0.2.10:4002' "$env_file"
                grep -qx 'export REGTEST_RGS_URL=http://192.0.2.10:19011/snapshot/v2' "$env_file"
                grep -qx 'export REGTEST_VSS_URL=http://192.0.2.10:9080/vss' "$env_file"
                grep -qx 'export REGTEST_LSP_P2P=192.0.2.10:20735' "$env_file"
                grep -qx 'export REGTEST_LSP_GRPC=127.0.0.1:14537' "$env_file"
                grep -qx 'export REGTEST_PAYER_P2P=127.0.0.1:30735' "$env_file"
                grep -qx 'export REGTEST_PAYER_GRPC=127.0.0.1:24537' "$env_file"

                ./stub-launcher up --dir "$PWD/state-keep" --offset 1000 > /dev/null
                grep -qx 'fresh' "$PWD/state-keep/export/disk-state"
                grep -qx 'sentinel-disk' "$PWD/state-keep/disk.qcow2"
                first_pub=$(< "$PWD/state-keep/id.pub")
                kill "$(cat "$PWD/state-keep/pid")" 2>/dev/null || true
                ./stub-launcher down --dir "$PWD/state-keep"
                [ ! -e "$PWD/state-keep/pid" ]
                grep -qx 'sentinel-disk' "$PWD/state-keep/disk.qcow2"

                ./stub-launcher up --dir "$PWD/state-keep" --offset 1000 --keep > /dev/null
                grep -qx 'kept' "$PWD/state-keep/export/disk-state"
                grep -qx 'sentinel-disk' "$PWD/state-keep/disk.qcow2"
                [ "$(< "$PWD/state-keep/id.pub")" != "$first_pub" ]
                cmp -s "$PWD/state-keep/id.pub" "$PWD/state-keep/control/authorized_keys"
                kill "$(cat "$PWD/state-keep/pid")" 2>/dev/null || true
                ./stub-launcher down --dir "$PWD/state-keep"
                [ ! -e "$PWD/state-keep/pid" ]
                grep -qx 'sentinel-disk' "$PWD/state-keep/disk.qcow2"

                ./stub-launcher up --dir "$PWD/state-keep" --offset 1000 > /dev/null
                grep -qx 'fresh' "$PWD/state-keep/export/disk-state"
                kill "$(cat "$PWD/state-keep/pid")" 2>/dev/null || true
                ./stub-launcher down --dir "$PWD/state-keep"

                cat > fail-launcher <<EOF
                #!${pkgs.runtimeShell}
                set -euo pipefail
                vm="${pkgs.coreutils}/bin/false"
                EOF
                cat ${./nix/regtest/launcher.sh} >> fail-launcher
                chmod +x fail-launcher
                if ./fail-launcher up --dir "$PWD/state-fail" --offset 1000 --client-bind 192.0.2.99 2> err; then exit 1; fi
                grep -qx "regtest-vm: the guest exited before it was ready; see $PWD/state-fail/console.log" err
                touch $out
              '';

          proxy-assertions = import ./tests/proxy-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.proxy;
          };

          relay-assertions = import ./tests/relay-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.relay;
          };

          relay-client-assertions = import ./tests/relay-client-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.relay-client;
          };

          security-assertions = import ./tests/security-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.security;
          };

          reserved-ports-assertions = import ./tests/reserved-ports-assertions.nix {
            inherit pkgs;
            defaultModule = self.nixosModules.default;
            bitcoindModule = self.nixosModules.bitcoind;
            rgsModule = self.nixosModules.rgs;
            relayModule = self.nixosModules.relay;
          };

          profiles-assertions = import ./tests/profiles-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.default;
            profiles = self.nixosModules.profiles;
          };

          status-assertions = import ./tests/status-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.default;
          };

          regtest-assertions = import ./tests/regtest-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.regtest;
          };

          rgs-assertions = import ./tests/rgs-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.rgs;
            vss = self.nixosModules.vss-server;
          };

          vss-server-assertions = import ./tests/vss-server-assertions.nix {
            inherit pkgs;
            module = self.nixosModules.vss-server;
          };

          init-roundtrip = import ./checks/init-roundtrip.nix {
            inherit pkgs;
            inherit (self.packages.${system}) tender-stack;
          };

          # Offline check only: advisories require network access.
          tender-stack-deny =
            let
              craneLib = crane.mkLib pkgs;
              inherit (self.packages.${system}.tender-stack.passthru) cargoVendorDir;
            in
            craneLib.cargoDeny {
              pname = "tender-stack";
              inherit (self.packages.${system}.tender-stack) version;
              inherit cargoVendorDir;
              src = lib.fileset.toSource {
                root = ./tools;
                fileset = lib.fileset.unions [
                  (craneLib.fileset.commonCargoSources ./tools)
                  ./tools/deny.toml
                ];
              };
            };

          tender-stack-lint =
            let
              craneLib = crane.mkLib pkgs;
              inherit (self.packages.${system}.tender-stack.passthru) cargoArtifacts cargoVendorDir src;
            in
            craneLib.cargoClippy {
              pname = "tender-stack";
              inherit (self.packages.${system}.tender-stack) version;
              inherit src cargoArtifacts cargoVendorDir;
              strictDeps = true;
              doInstallCargoArtifacts = false;
              cargoExtraArgs = "--workspace --locked";
              cargoClippyExtraArgs = "--all-targets -- -D warnings";
              env.TENDER_STACK_TEMPLATE_DIR = "${./templates/default}";
              env.TENDER_STACK_SKILL_PATH = "${./skills/deploy-tender-stack/SKILL.md}";
              nativeBuildInputs = [ pkgs.rustfmt ];
              preBuild = ''
                cargo fmt --all --check
              '';
            };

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

          repo-hygiene =
            pkgs.runCommand "repo-hygiene"
              {
                nativeBuildInputs = [ pkgs.shellcheck ];
              }
              ''
                cd ${self}
                [ -x ./checks/repo-hygiene.sh ] || { echo "checks/repo-hygiene.sh is not executable" >&2; exit 1; }
                [ -x ./.githooks/pre-commit ] || { echo ".githooks/pre-commit is not executable" >&2; exit 1; }
                shellcheck ./checks/repo-hygiene.sh ./.githooks/pre-commit
                bash ./checks/repo-hygiene.sh
                touch $out
              '';
        }
        // lib.optionalAttrs (system == "x86_64-linux") {
          # Evaluates the scanned host, assertions included, without building it.
          cve-scan-eval = pkgs.writeText "cve-scan-eval" (
            builtins.unsafeDiscardStringContext self.nixosConfigurations.cve-scan.config.system.build.toplevel.drvPath
          );
        }
      );

      nixosTests = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          runVMTest =
            test:
            pkgs.testers.runNixOSTest {
              imports = [
                test
                { defaults.virtualisation.cores = lib.mkDefault 4; }
              ];
            };
          deploymentTests = import ./tests/deployment.nix {
            module = self.nixosModules.default;
            upstreamPackage = self.packages.${system}.ldk-server-upstream;
          };
          bootstrapTests = import ./tests/bootstrap.nix {
            module = self.nixosModules.deployment;
            ldkServer = self.nixosModules.ldk-server;
          };
          # tender-lsp-3 requires the fork's splice keys in [liquidity.lsps2_service].
          ldkServerPrevious = pkgs.callPackage ./nix/ldk-server/package.nix {
            src = ldk-server-previous;
            version = "0.1.0-unstable-2026-12-15";
            cargoHash = "sha256-plrq3f7noN/X41qrutSu3THVh/S3nypN5DeEg0rxP64=";
            homepage = "https://github.com/amackillop/ldk-server";
            lsps2Service = true;
            lsps2Splice = true;
            lsps2FundingCoins = false;
            lsps2RequireToken = false;
            stateGeneration = 3;
          };
          vssServerPrevious = pkgs.callPackage ./nix/vss-server/package.nix {
            src = vss-server-previous;
            version = "0.1.0-alpha.0-unstable-2026-10-14";
            cargoHash = "sha256-RAXVVZa1xYjHC7aRyjl/Xbg/GNbHfJN6HZmLiuL0m+c=";
            homepage = "https://github.com/lightningdevkit/vss-server";
          };
        in
        {
          metrics = runVMTest (import ./tests/metrics.nix { module = self.nixosModules.default; });

          ipv6-listeners = runVMTest (
            import ./tests/ipv6-listeners.nix { module = self.nixosModules.default; }
          );

          bitcoind = runVMTest (import ./tests/bitcoind.nix { module = self.nixosModules.bitcoind; });

          deployment-private = runVMTest deploymentTests.private;

          deployment-routing = runVMTest deploymentTests.routing;

          deployment-wallet = runVMTest deploymentTests.wallet;

          deployment-full-lsp = runVMTest deploymentTests.full-lsp;

          bootstrap-full-lsp = runVMTest bootstrapTests.full-lsp;

          bootstrap-edge = runVMTest bootstrapTests.edge;

          bootstrap-wallet = runVMTest bootstrapTests.wallet;

          esplora-regtest = runVMTest (
            import ./tests/esplora-regtest.nix { module = self.nixosModules.esplora; }
          );

          ldk-server-regtest = runVMTest (
            import ./tests/ldk-server.nix { module = self.nixosModules.ldk-server; }
          );

          ldk-server-lsps2 = runVMTest (
            import ./tests/ldk-server-lsps2.nix {
              module = self.nixosModules.ldk-server;
              package = self.packages.${system}.ldk-server;
            }
          );

          ldk-server-utxo-pool = runVMTest (
            import ./tests/ldk-server-utxo-pool.nix {
              module = self.nixosModules.default;
              package = self.packages.${system}.ldk-server;
            }
          );

          ldk-server-upstream-regtest = runVMTest (
            import ./tests/ldk-server-upstream.nix {
              module = self.nixosModules.ldk-server;
              package = self.packages.${system}.ldk-server-upstream;
            }
          );

          ldk-server-upgrade = runVMTest (
            import ./tests/ldk-server-upgrade.nix {
              module = self.nixosModules.ldk-server;
              package = self.packages.${system}.ldk-server;
              previous = ldkServerPrevious;
              upstream = self.packages.${system}.ldk-server-upstream;
            }
          );

          ldk-server-compat = runVMTest (
            import ./tests/ldk-server-compat.nix {
              bitcoindModule = self.nixosModules.bitcoind;
              fork = self.packages.${system}.ldk-server;
              upstream = self.packages.${system}.ldk-server-upstream;
              previous = ldkServerPrevious;
            }
          );

          ldk-server-lan = runVMTest (
            import ./tests/ldk-server-lan.nix { module = self.nixosModules.ldk-server; }
          );

          bitcoind-lan = runVMTest (import ./tests/bitcoind-lan.nix { module = self.nixosModules.bitcoind; });

          fulcrum-lan = runVMTest (import ./tests/fulcrum-lan.nix { module = self.nixosModules.fulcrum; });

          fulcrum-mainnet = runVMTest (
            import ./tests/fulcrum-mainnet.nix { module = self.nixosModules.fulcrum; }
          );

          fulcrum-regtest = runVMTest (
            import ./tests/fulcrum-regtest.nix { module = self.nixosModules.fulcrum; }
          );

          rgs = runVMTest (
            import ./tests/rgs.nix {
              module = self.nixosModules.rgs;
              statusModule = self.nixosModules.status;
            }
          );

          rgs-utxo-spentness = runVMTest (
            import ./tests/rgs-utxo-spentness.nix {
              module = self.nixosModules.rgs;
              statusModule = self.nixosModules.status;
            }
          );

          regtest = runVMTest (import ./tests/regtest.nix { module = self.nixosModules.regtest; });

          proxy = runVMTest (
            import ./tests/proxy.nix {
              module = self.nixosModules.proxy;
              statusModule = self.nixosModules.status;
            }
          );

          relay-https = runVMTest (import ./tests/relay-https.nix { module = self.nixosModules.default; });

          relay-p2p = runVMTest (import ./tests/relay-p2p.nix { module = self.nixosModules.default; });

          profiles = runVMTest (import ./tests/profiles.nix { module = self.nixosModules.profiles; });

          status = runVMTest (import ./tests/status.nix { module = self.nixosModules.profiles; });

          security = runVMTest (import ./tests/security.nix { module = self.nixosModules.security; });

          rgs-lan = runVMTest (import ./tests/rgs-lan.nix { module = self.nixosModules.rgs; });

          remote-bitcoind = runVMTest (
            import ./tests/remote-bitcoind.nix { module = self.nixosModules.default; }
          );

          vss-server = runVMTest (import ./tests/vss-server.nix { module = self.nixosModules.vss-server; });

          vss-server-lease = runVMTest (
            import ./tests/vss-server-lease.nix {
              module = self.nixosModules.vss-server;
              package = self.packages.${system}.vss-server;
              previous = vssServerPrevious;
            }
          );

          vss-server-backup = runVMTest (
            import ./tests/vss-server-backup.nix { module = self.nixosModules.vss-server; }
          );

          vss-server-backup-s3 = runVMTest (
            import ./tests/vss-server-backup-s3.nix { module = self.nixosModules.vss-server; }
          );

          vss-server-lan = runVMTest (
            import ./tests/vss-server-lan.nix { module = self.nixosModules.vss-server; }
          );
        }
      );

      nixosConfigurations.cve-scan = lib.nixosSystem {
        system = "x86_64-linux";
        modules = [ (import ./nix/cve-scan.nix { module = self.nixosModules.default; }) ];
      };

      templates.default = {
        path = ./templates/default;
        description = "One host described by tender-stack.toml, with a local VM";
      };

      overlays.default = _final: prev: {
        tender-stack = mkPackages prev;
      };

      nixosModules = {
        default = {
          _file = ./flake.nix;
          key = "tender-stack#default";
          imports = [
            self.nixosModules.bitcoind
            self.nixosModules.deployment
            self.nixosModules.esplora
            self.nixosModules.fulcrum
            self.nixosModules.ldk-server
            self.nixosModules.metrics
            self.nixosModules.profiles
            self.nixosModules.proxy
            self.nixosModules.relay
            self.nixosModules.relay-client
            self.nixosModules.rgs
            self.nixosModules.regtest
            self.nixosModules.security
            self.nixosModules.status
            self.nixosModules.vss-server
          ];
        };

        bitcoind = {
          _file = ./nix/bitcoind/module.nix;
          key = "tender-stack#bitcoind";
          imports = [
            packagesOption
            ./nix/bitcoind/module.nix
          ];
        };

        deployment = {
          _file = ./nix/deployment/module.nix;
          key = "tender-stack#deployment";
          imports = [
            self.nixosModules.metrics
            self.nixosModules.profiles
            self.nixosModules.proxy
            ./nix/deployment/module.nix
          ];
        };

        esplora = {
          _file = ./nix/esplora/module.nix;
          key = "tender-stack#esplora";
          imports = [
            packagesOption
            self.nixosModules.bitcoind
            ./nix/esplora/module.nix
          ];
        };

        fulcrum = {
          _file = ./nix/fulcrum/module.nix;
          key = "tender-stack#fulcrum";
          imports = [
            packagesOption
            self.nixosModules.bitcoind
            ./nix/fulcrum/module.nix
          ];
        };

        ldk-server = {
          _file = ./nix/ldk-server/module.nix;
          key = "tender-stack#ldk-server";
          imports = [
            packagesOption
            self.nixosModules.bitcoind
            ./nix/ldk-server/module.nix
          ];
        };

        metrics = {
          _file = ./nix/metrics/module.nix;
          key = "tender-stack#metrics";
          imports = [
            packagesOption
            self.nixosModules.esplora
            self.nixosModules.status
            self.nixosModules.vss-server
            ./nix/metrics/module.nix
          ];
        };

        profiles = {
          _file = ./nix/profiles/module.nix;
          key = "tender-stack#profiles";
          imports = [
            self.nixosModules.bitcoind
            self.nixosModules.esplora
            self.nixosModules.fulcrum
            self.nixosModules.ldk-server
            self.nixosModules.rgs
            self.nixosModules.security
            self.nixosModules.status
            self.nixosModules.vss-server
            ./nix/profiles/module.nix
          ];
        };

        proxy = {
          _file = ./nix/proxy/module.nix;
          key = "tender-stack#proxy";
          imports = [
            packagesOption
            self.nixosModules.esplora
            self.nixosModules.rgs
            self.nixosModules.vss-server
            ./nix/proxy/module.nix
          ];
        };

        relay = {
          _file = ./nix/relay/module.nix;
          key = "tender-stack#relay";
          imports = [ ./nix/relay/module.nix ];
        };

        relay-client = {
          _file = ./nix/relay-client/module.nix;
          key = "tender-stack#relay-client";
          imports = [ ./nix/relay-client/module.nix ];
        };

        rgs = {
          _file = ./nix/rgs/module.nix;
          key = "tender-stack#rgs";
          imports = [
            packagesOption
            self.nixosModules.bitcoind
            ./nix/rgs/module.nix
          ];
        };

        regtest = {
          _file = ./nix/regtest/module.nix;
          key = "tender-stack#regtest";
          imports = [
            packagesOption
            self.nixosModules.esplora
            self.nixosModules.ldk-server
            self.nixosModules.rgs
            self.nixosModules.vss-server
            ./nix/regtest/module.nix
          ];
        };

        security = {
          _file = ./nix/security/module.nix;
          key = "tender-stack#security";
          imports = [ ./nix/security/module.nix ];
        };

        status = {
          _file = ./nix/status/module.nix;
          key = "tender-stack#status";
          imports = [
            self.nixosModules.bitcoind
            self.nixosModules.esplora
            self.nixosModules.fulcrum
            self.nixosModules.ldk-server
            self.nixosModules.rgs
            self.nixosModules.vss-server
            ./nix/status/module.nix
          ];
        };

        vss-server = {
          _file = ./nix/vss-server/module.nix;
          key = "tender-stack#vss-server";
          imports = [
            packagesOption
            ./nix/vss-server/module.nix
          ];
        };
      };

      packages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        mkPackages pkgs
        // {
          default = self.packages.${system}.tender-stack;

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
        }
      );

      devShells = forAllSystems (system: {
        default = nixpkgs.legacyPackages.${system}.mkShell {
          packages = with nixpkgs.legacyPackages.${system}; [
            deadnix
            just
            nix-fast-build
            nixfmt
            shellcheck
            statix
            vulnix

            cargo
            cargo-audit
            cargo-deny
            clippy
            rustc
            rustfmt
          ];
          shellHook = ''
            git config core.hooksPath .githooks
          '';
        };
      });
    };
}
