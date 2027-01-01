{ self, pkgs }:
let
  inherit (pkgs) lib;

  eval = pkgs.nixos [
    self.nixosModules.default
    {
      services = {
        tender-stack = {
          vss-server = {
            mutinynet = {
              enable = true;
              maxRequestBodySize = 4 * 1024 * 1024;
              backup = {
                enable = true;
                directory = "/mnt/backup/vss-mutinynet";
              };
            };
            testnet4 = {
              enable = true;
              backup = {
                enable = true;
                directory = "/mnt/backup/vss-testnet4";
                encryption = {
                  enable = true;
                  passphraseFile = "/run/secrets/vss-testnet4-pass";
                };
              };
            };
            signet = {
              enable = true;
              backup = {
                enable = true;
                type = "s3";
                encryption = {
                  enable = true;
                  passphraseFile = "/run/secrets/vss-signet-pass";
                };
                s3 = {
                  bucket = "vss-signet";
                  endpoint = "s3.example.test";
                  region = "us-east-1";
                  path = "/vss-signet";
                  keyFile = "/run/secrets/vss-signet-s3-key";
                  secretKeyFile = "/run/secrets/vss-signet-s3-secret";
                  caCertFile = "/etc/ssl/certs/s3-ca.crt";
                };
              };
            };
          };
          bitcoind.mutinynet = {
            enable = true;
            rpc = {
              bind = [ "192.0.2.1" ];
              allowFrom = [ "192.0.2.2" ];
              users.test = {
                passwordFile = "/run/secrets/test";
                calls = [ "getblockchaininfo" ];
              };
            };
          };
          esplora = {
            mutinynet.enable = true;
            testnet4 = {
              enable = true;
              bitcoind.remote = {
                address = "192.0.2.10";
                port = 48332;
                user = "remote";
                passwordFile = "/run/secrets/remote-rpc";
              };
            };
          };
          fulcrum = {
            mutinynet.enable = true;
            testnet4 = {
              enable = true;
              bitcoind.remote = {
                address = "192.0.2.10";
                port = 48332;
                user = "remote";
                passwordFile = "/run/secrets/remote-rpc";
              };
            };
          };
          rgs.mutinynet = {
            enable = true;
            backup = {
              enable = true;
              directory = "/mnt/backup/rgs";
            };
          };
          ldk-server.mutinynet = {
            enable = true;
            grpc.tlsHosts = [
              "lsp.example.test"
              "fd00::1"
            ];
            lsps2 = {
              enable = true;
              openingFeePpm = 10000;
              minOpeningFeeMsat = 0;
              minPaymentSizeMsat = 1010102;
              maxPaymentSizeMsat = 250000000;
              overProvisioningPpm = 1000000;
              requireTokenFile = "/run/secrets/lsps2-token";
            };
          };
          regtest.enable = true;
          status.enable = true;
          metrics.enable = true;
          proxy = {
            enable = true;
            bindAddresses = [ "192.0.2.1" ];
            acme = {
              enable = true;
              email = "ops@example.test";
              acceptTerms = true;
              dnsProvider = "cloudflare";
            };
            vss.mutinynet = {
              enable = true;
              domain = "vss.example.test";
            };
          };
          relay = {
            enable = true;
            tunnels.origin = {
              publicKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
              address = "198.51.100.2";
              sniNames = [ "vss.example.test" ];
              tcpForwards = [
                {
                  listenPort = 39735;
                  targetPort = 39735;
                }
              ];
            };
          };
          relay-client = {
            enable = true;
            interface = "wg-relay-cli";
            endpoint = "relay.example.test:51820";
            serverPublicKey = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA=";
            serverAddress = "198.51.100.1";
            address = "198.51.100.3";
            allowedTCPPorts = [
              443
              39735
            ];
          };
        };
        nscd = {
          enable = true;
          enableNsncd = false;
        };
      };
      system.stateVersion = lib.trivial.release;
    }
  ];

  nixPrefix = "${toString ../nix}/";

  ownedServices = lib.unique (
    lib.concatMap (def: builtins.attrNames def.value) (
      builtins.filter (
        def: lib.hasPrefix nixPrefix def.file
      ) eval.options.systemd.services.definitionsWithLocations
    )
  );

  execKeys = [
    "ExecStartPre"
    "ExecStart"
    "ExecStartPost"
    "ExecStop"
    "ExecStopPost"
    "ExecCondition"
    "ExecReload"
  ];

  execLines = lib.concatMap (
    name:
    let
      sc = eval.config.systemd.services.${name}.serviceConfig or { };
    in
    lib.concatMap (key: map toString (lib.toList (sc.${key} or [ ]))) execKeys
  ) ownedServices;

  wrapperPackages = builtins.filter (
    p:
    let
      name = lib.getName p;
    in
    lib.hasPrefix "pgbackrest-" name
    || lib.hasPrefix "bitcoin-cli-" name
    || lib.hasPrefix "psql-" name
    || lib.hasPrefix "ldk-server-cli-" name
    || lib.hasPrefix "ldk-server-export-seed-" name
    || lib.hasPrefix "tender-stack-relay-" name
  ) eval.config.environment.systemPackages;

  execFile = pkgs.writeText "shellcheck-service-execs" (lib.concatStringsSep "\n" execLines);
in
pkgs.runCommand "shellcheck-services" { nativeBuildInputs = [ pkgs.shellcheck ]; } ''
  set -euo pipefail
  shopt -s nullglob

  extract_tokens() {
    grep -oE '/nix/store/[^[:space:]"'"'"'`()<>|;&]+' "$1" || true
  }

  is_shell_script() {
    local f=$1
    [ -f "$f" ] && [ -r "$f" ] || return 1
    local first=""
    IFS= read -r -n 256 first < "$f" || true
    [[ $first =~ ^#!.*(/bin/(ba)?sh|env[[:space:]]+(ba)?sh)([[:space:]]|$) ]]
  }

  declare -A seen=()
  declare -a level0=()

  while IFS= read -r tok; do
    if is_shell_script "$tok" && [ -z "''${seen[$tok]:-}" ]; then
      seen[$tok]=1
      level0+=("$tok")
    fi
  done < <(extract_tokens ${execFile})

  for bin_dir in ${lib.escapeShellArgs (map (p: "${p}/bin") wrapperPackages)}; do
    for f in "$bin_dir"/*; do
      if is_shell_script "$f" && [ -z "''${seen[$f]:-}" ]; then
        seen[$f]=1
        level0+=("$f")
      fi
    done
  done

  # Scan discovered scripts one level deeper to catch nested helpers (e.g. *-verify, pgbackrest-*).
  for s in "''${level0[@]}"; do
    while IFS= read -r tok; do
      if is_shell_script "$tok" && [ -z "''${seen[$tok]:-}" ]; then
        seen[$tok]=1
      fi
    done < <(extract_tokens "$s")
  done

  mapfile -t scripts < <(printf '%s\n' "''${!seen[@]}" | sort)

  expected_patterns=(
    '*-bitcoind-mutinynet-rpcauth'
    '*-bitcoind-mutinynet-await-binds'
    '*-esplora-mutinynet-cookie'
    '*-esplora-testnet4-remote-cookie'
    '*-fulcrum-testnet4-start'
    '*-rgs-mutinynet-freshness-check'
    '*-ldk-server-mutinynet-tls-check'
    '*-ldk-server-mutinynet-state-guard'
    '*-ldk-server-mutinynet-start'
    '*-ldk-server-mutinynet-rpc-password'
    '*/bin/bitcoin-cli-mutinynet'
    '*/bin/psql-vss-mutinynet'
    '*/bin/psql-rgs-mutinynet'
    '*/bin/ldk-server-cli-mutinynet'
    '*/bin/ldk-server-export-seed-mutinynet'
    '*-vss-mutinynet-postgresql-check-legacy'
    '*-vss-mutinynet-postgresql-init'
    '*-vss-mutinynet-postgresql-wait-recovery'
    '*-vss-mutinynet-postgresql-ensure'
    '*-vss-mutinynet-postgresql-checkpoint'
    '*-vss-mutinynet-postgresql-backup'
    '*-vss-mutinynet-postgresql-backup-check'
    '*-vss-mutinynet-postgresql-verify'
    '*/bin/pgbackrest-vss-mutinynet-postgresql'
    '*-pgbackrest-vss-mutinynet-postgresql-cmd'
    '*/bin/pgbackrest-vss-testnet4-postgresql'
    '*-pgbackrest-vss-testnet4-postgresql-cmd'
    '*/bin/pgbackrest-vss-signet-postgresql'
    '*-pgbackrest-vss-signet-postgresql-cmd'
    '*-rgs-mutinynet-postgresql-backup'
    '*-rgs-mutinynet-postgresql-backup-check'
    '*-rgs-mutinynet-postgresql-verify'
    '*/bin/pgbackrest-rgs-mutinynet-postgresql'
    '*-pgbackrest-rgs-mutinynet-postgresql-cmd'
    '*-unit-script-regtest-export-start/bin/regtest-export-start'
    '*-unit-script-regtest-payer-pre-start/bin/regtest-payer-pre-start'
    '*-proxy-await-binds'
    '*-tender-stack-proxy-cert-check'
    '*-tender-stack-relay-key'
    '*-tender-stack-relay-wg-up'
    '*-tender-stack-relay-wg-down'
    '*/bin/tender-stack-relay-pubkey'
    '*-tender-stack-relay-client-key'
    '*-tender-stack-relay-client-wg-up'
    '*-tender-stack-relay-client-wg-down'
    '*-tender-stack-relay-client-endpoint'
    '*-tender-stack-relay-client-check'
    '*/bin/tender-stack-relay-client-pubkey'
    '*-tender-stack-metrics-collect'
  )

  for pat in "''${expected_patterns[@]}"; do
    matched=0
    for s in "''${scripts[@]}"; do
      if [[ $s == $pat ]]; then
        matched=1
        break
      fi
    done
    if [ "$matched" -eq 0 ]; then
      echo "shellcheck-services: expected script pattern not discovered: $pat" >&2
      exit 1
    fi
  done

  printf 'Checked %d scripts:\n' "''${#scripts[@]}"
  printf '  %s\n' "''${scripts[@]}"

  status=0
  for s in "''${scripts[@]}"; do
    if ! shellcheck "$s"; then
      status=1
    fi
  done
  [ "$status" -eq 0 ]
  touch "$out"
''
