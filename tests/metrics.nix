# Spec: specs/architecture.md: metrics on the full LSP profile on regtest, scraped locally and pushed by vmagent to another host.
{ module }:
let
  tokenFile = "/run/metrics-secrets/bearer-token";
  collectorFqdn = "collector.metrics.test";

  mkCerts =
    pkgs:
    pkgs.runCommand "metrics-test-certs" { nativeBuildInputs = [ pkgs.openssl ]; } ''
      mkdir -p "$out"
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -nodes -keyout ca.key -out "$out/ca.crt" \
        -days 3650 -subj "/CN=metrics-test-ca" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign,cRLSign"
      openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -nodes -keyout "$out/server.key" -out server.csr \
        -subj "/CN=${collectorFqdn}"
      openssl x509 -req -in server.csr \
        -CA "$out/ca.crt" -CAkey ca.key -CAcreateserial \
        -out "$out/server.crt" -days 3650 \
        -extfile <(printf 'subjectAltName=DNS:%s\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\n' "${collectorFqdn}")
    '';

  # Test-only node secrets; ids from `lightning-hsmtool getnodeid`.
  clnNodes = {
    alice = {
      byte = "01";
      id = "026f61d7ee82f937f9697f4f3e44bfaaa25849cc4f526b3a57326130eba6346002";
      port = 19846;
    };
    bob = {
      byte = "02";
      id = "02d2386ed5a48892775c839c5f311a12f4b35e557aada2ac726a675b1cef0c19ee";
      port = 19847;
    };
  };
in
{
  name = "metrics";

  nodes = {
    server =
      {
        config,
        lib,
        nodes,
        pkgs,
        ...
      }:
      let
        certs = mkCerts pkgs;
        bitcoind = config.services.bitcoind.regtest;
        inherit (config.services.tender-stack.bitcoind.regtest) rpc;
        bitcoin-cli = pkgs.writeShellScript "bitcoin-cli" ''
          exec ${bitcoind.package}/bin/bitcoin-cli -rpccookiefile=${rpc.cookieFile} "$@"
        '';
      in
      {
        imports = [ module ];
        security.pki.certificateFiles = [ "${certs}/ca.crt" ];
        networking.nameservers = [ "127.0.0.1" ];
        services = {
          dnsmasq = {
            enable = true;
            resolveLocalQueries = false;
            settings = {
              listen-address = "127.0.0.1";
              bind-interfaces = true;
              no-resolv = true;
              no-hosts = true;
              address = [ "/${collectorFqdn}/${nodes.receiver.networking.primaryIPAddress}" ];
            };
          };
          resolved = {
            enable = true;
            settings.Resolve.DNSSEC = "false";
          };
          tender-stack = {
            profiles.fullLsp = {
              enable = true;
              network = "regtest";
              rgs = {
                enable = true;
                peers = [ "${clnNodes.alice.id}@127.0.0.1:${toString clnNodes.alice.port}" ];
              };
              lsps2 = {
                openingFeePpm = 10000;
                minOpeningFeeMsat = 0;
                minPaymentSizeMsat = 1010102;
                maxPaymentSizeMsat = 250000000;
                overProvisioningPpm = 1000000;
              };
            };
            metrics = {
              enable = true;
              collectInterval = "10s";
              vmagent = {
                enable = true;
                scrapeInterval = "5s";
                remoteWrite = {
                  url = "https://${collectorFqdn}:8428/api/v1/write";
                  bearerTokenFile = tokenFile;
                };
                externalLabels.env = "regtest-test";
              };
            };
          };
        };
        virtualisation = {
          memorySize = 3072;
          diskSize = 4096;
        };

        systemd.services = {
          # Random per boot, so the token is in no store path.
          metrics-test-token = {
            requiredBy = [ "tender-stack-vmagent.service" ];
            before = [ "tender-stack-vmagent.service" ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              UMask = "0077";
            };
            script = ''
              mkdir -p ${dirOf tokenFile}
              od -An -N32 -tx1 /dev/urandom | tr -d ' \n' > ${tokenFile}
            '';
          };
        }
        // lib.mapAttrs' (
          name: node:
          lib.nameValuePair "cln-${name}" {
            wantedBy = [ "multi-user.target" ];
            wants = [ "bitcoind-regtest.service" ];
            after = [ "bitcoind-regtest.service" ];
            preStart = ''
              mkdir -p /var/lib/cln-${name}/regtest
              [ -e /var/lib/cln-${name}/regtest/hsm_secret ] ||
                printf '\x${node.byte}%.0s' $(seq 32) > /var/lib/cln-${name}/regtest/hsm_secret
            '';
            serviceConfig = {
              ExecStart = lib.escapeShellArgs [
                "${pkgs.clightning}/bin/lightningd"
                "--network=regtest"
                "--lightning-dir=/var/lib/cln-${name}"
                "--addr=127.0.0.1:${toString node.port}"
                "--bitcoin-cli=${bitcoin-cli}"
                "--bitcoin-rpcport=${toString rpc.port}"
                "--developer"
                "--dev-fast-gossip"
                "--log-file=-"
              ];
              SupplementaryGroups = [ rpc.group ];
              Restart = "on-failure";
            };
          }
        ) clnNodes;

        environment.systemPackages = [
          bitcoind.package
          pkgs.clightning
          pkgs.curl
        ];
      };

    receiver =
      { pkgs, ... }:
      let
        certs = mkCerts pkgs;
        receiver =
          pkgs.writers.writePython3 "remote-write-receiver"
            {
              libraries = [ pkgs.python3Packages.zstandard ];
              flakeIgnore = [ "E501" ];
            }
            ''
              import hashlib
              import http.server
              import json
              import os
              import ssl

              import zstandard

              STATE = os.environ["STATE_DIRECTORY"]


              class Handler(http.server.BaseHTTPRequestHandler):
                  def do_POST(self):
                      body = self.rfile.read(int(self.headers["Content-Length"]))
                      expected = None
                      if os.path.exists("/run/receiver-token"):
                          with open("/run/receiver-token") as f:
                              expected = "Bearer " + f.read()
                      if self.path != "/api/v1/write":
                          status = 404
                      elif expected is None:
                          status = 503
                      elif self.headers["Authorization"] != expected:
                          status = 401
                      else:
                          status = 204
                          if self.headers["Content-Encoding"] == "zstd":
                              with open(f"{STATE}/payload", "ab") as f:
                                  f.write(zstandard.ZstdDecompressor().decompressobj().decompress(body))
                      with open(f"{STATE}/requests", "a") as f:
                          f.write(json.dumps({"status": status, "sha256": hashlib.sha256(body).hexdigest(), "bytes": len(body), "encoding": self.headers["Content-Encoding"]}) + "\n")
                      self.send_response(status)
                      if status != 204:
                          self.send_header("Content-Length", "0")
                      self.end_headers()


              ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
              ctx.load_cert_chain("${certs}/server.crt", "${certs}/server.key")
              server = http.server.ThreadingHTTPServer(("0.0.0.0", 8428), Handler)
              server.socket = ctx.wrap_socket(server.socket, server_side=True)
              server.serve_forever()
            '';
      in
      {
        security.pki.certificateFiles = [ "${certs}/ca.crt" ];
        networking.firewall.allowedTCPPorts = [ 8428 ];
        systemd.services.receiver = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            ExecStart = receiver;
            StateDirectory = "receiver";
          };
        };
        environment.systemPackages = [ pkgs.curl ];
      };

    lateBind =
      { pkgs, ... }:
      {
        imports = [ module ];
        virtualisation.vlans = [ ];
        services.tender-stack = {
          status.enable = true;
          metrics = {
            enable = true;
            nodeExporter = {
              bind = "192.0.2.21";
              firewall.managed = false;
            };
          };
        };
        environment.systemPackages = [ pkgs.curl ];
      };
  };

  testScript =
    { nodes, ... }:
    let
      receiverIp = nodes.receiver.networking.primaryIPAddress;
    in
    ''
      import json
      import shlex

      UNITS = ["tender-stack-node-exporter.service", "tender-stack-vmagent.service", "tender-stack-metrics-collect.timer"]
      ESPLORA_METRICS = "http://127.0.0.1:4228/metrics"


      def cli(node, command):
          return json.loads(server.succeed(f"lightning-cli --network=regtest --lightning-dir=/var/lib/cln-{node} {command}"))


      def scrape():
          return server.succeed("curl -sSf http://127.0.0.1:9100/metrics")


      def sample(text, series):
          values = [line.rsplit(" ", 1)[1] for line in text.splitlines() if line.startswith((series + " ", series + "{"))]
          assert values, (series, text)
          return float(values[0])


      def requests():
          return [json.loads(line) for line in receiver.succeed("cat /var/lib/receiver/requests").splitlines()]


      start_all()
      server.wait_for_unit("multi-user.target")
      server.wait_for_unit("dnsmasq.service")
      server.wait_for_unit("systemd-resolved.service")
      receiver.wait_for_unit("receiver.service")
      receiver.wait_for_open_port(8428)

      with subtest("collector resolves via local DNS and vmagent keeps AF_INET/AF_INET6 only"):
          hosts = server.succeed("cat /etc/hosts")
          assert "${collectorFqdn}" not in hosts, hosts
          resolved = server.succeed("resolvectl query ${collectorFqdn}")
          assert "${receiverIp}" in resolved, resolved
          ahosts = server.succeed("getent ahostsv4 ${collectorFqdn}")
          assert "${receiverIp}" in ahosts, ahosts
          families = server.succeed("systemctl show -P RestrictAddressFamilies tender-stack-vmagent.service").split()
          assert families == ["AF_INET", "AF_INET6"], families

      # Withheld until the receiver has refused a write, so a resend is observed.
      receiver.wait_until_succeeds("grep -q '\"status\": 503' /var/lib/receiver/requests", timeout=120)
      token = server.succeed("cat ${tokenFile}")
      assert len(token) == 64, len(token)
      receiver.succeed(f"umask 077 && printf %s {token} > /run/receiver-token")

      server.wait_for_unit("bitcoind-regtest.service")
      for node in ["alice", "bob"]:
          server.wait_until_succeeds(f"lightning-cli --network=regtest --lightning-dir=/var/lib/cln-{node} getinfo")
      btc = "runuser -u bitcoind-regtest -- bitcoin-cli -regtest -rpccookiefile=/run/bitcoind-regtest/cookie"
      address = cli("alice", "newaddr bech32")["bech32"]
      server.succeed(f"{btc} generatetoaddress 101 {address}")
      server.wait_until_succeeds(
          "lightning-cli --network=regtest --lightning-dir=/var/lib/cln-alice getinfo | grep -q '\"blockheight\": 101'"
      )
      cli("alice", "connect ${clnNodes.bob.id}@127.0.0.1:${toString clnNodes.bob.port}")
      cli("alice", "-k fundchannel id=${clnNodes.bob.id} amount=1000000 announce=true")
      server.succeed(f"{btc} generatetoaddress 6 {address}")

      for unit in ["esplora-regtest", "vss-server-regtest", "ldk-server-regtest", "rgs-regtest"]:
          server.wait_for_unit(f"{unit}.service")
      server.wait_until_succeeds("ldk-server-cli-regtest get-node-info")
      # Bounded v2 symlinks cover the finite delta window (boundSymlinksToScope = true).
      server.wait_until_succeeds("test -s /var/lib/rgs-regtest/symlinks/update_time.txt", timeout=900)

      with subtest("units are active and tender-stack status watches the daemons, not the collection"):
          for unit in UNITS:
              server.wait_for_unit(unit)
          server.wait_until_succeeds("tender-stack status --check", timeout=120)
          status, out = server.execute("tender-stack status --json --check")
          assert status == 0, (status, out)
          report = json.loads(out)
          watched = [e["unit"] for e in report["units"] + report["checks"]]
          assert "tender-stack-node-exporter.service" in watched and "tender-stack-vmagent.service" in watched, watched
          assert not any(u.startswith("tender-stack-metrics-collect") for u in watched), watched

      with subtest("node_exporter serves the host's metrics and tender-stack's"):
          server.wait_until_succeeds("curl -sSf http://127.0.0.1:9100/metrics | grep -x 'tender_stack_healthy 1'", timeout=60)
          assert server.succeed("stat -c '%a %U' /run/tender-stack-metrics/tender-stack.prom").split() == ["644", "root"]
          # A collection from before the block or snapshot may still be served.
          for series in ["^tender_stack_esplora_tip_height{.* 107$", "^tender_stack_rgs_update_timestamp_seconds{"]:
              server.wait_until_succeeds(f"curl -sSf http://127.0.0.1:9100/metrics | grep '{series}'", timeout=60)
          text = scrape()
          for name in [
              "node_cpu_seconds_total",
              "node_memory_MemTotal_bytes",
              "node_network_receive_bytes_total",
              "tender_stack_status_scrape_timestamp_seconds",
              "tender_stack_unit_healthy",
              "tender_stack_bitcoind_blocks",
              "tender_stack_esplora_tip_height",
              "tender_stack_rgs_update_timestamp_seconds",
              "tender_stack_rgs_dual_endpoints",
              "tender_stack_rgs_channels_kept",
              "tender_stack_rgs_channels_candidate",
              "tender_stack_rgs_nodes_kept",
              "tender_stack_rgs_nodes_candidate",
              "tender_stack_rgs_pinned_nodes",
              "tender_stack_rgs_pinned_channels",
              "tender_stack_rgs_channels_entered_7d",
              "tender_stack_rgs_channels_evicted_7d",
              "tender_stack_rgs_nodes_entered_7d",
              "tender_stack_rgs_nodes_evicted_7d",
              "tender_stack_ldk_best_block_height",
              "tender_stack_ldk_spendable_onchain_balance_sats",
              "tender_stack_lsps2_confirmed_utxo_count",
              "tender_stack_lsps2_confirmed_utxo_total_sats",
              "tender_stack_lsps2_confirmed_utxo_largest_sats",
              "tender_stack_lsps2_unconfirmed_change_sats",
              "tender_stack_lsps2_active_buy_reservations",
          ]:
              sample(text, name)
          assert sample(text, "node_textfile_scrape_error") == 0
          for collector in ["cpu", "diskstats", "filesystem", "meminfo", "netdev", "textfile"]:
              assert f'node_scrape_collector_success{{collector="{collector}"}} 1\n' in text, collector
          node_id = json.loads(server.succeed("ldk-server-cli-regtest get-node-info"))["node_id"]
          assert len(node_id) == 66 and node_id not in text and "node_id" not in text

      with subtest("the timer collects again"):
          first = int(sample(scrape(), "tender_stack_status_scrape_timestamp_seconds"))
          server.wait_until_succeeds(
              f"awk '$1 == \"tender_stack_status_scrape_timestamp_seconds\" && $2 > {first} {{ found = 1 }} END {{ exit !found }}' /run/tender-stack-metrics/tender-stack.prom",
              timeout=60,
          )

      with subtest("esplora and vss answer /metrics"):
          vss = "http://127.0.0.1:18080/metrics"
          for url in [ESPLORA_METRICS, vss]:
              code = server.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {url}")
              assert code == "200", (url, code)

      with subtest("vmagent pushes all three jobs with the token"):
          pushed = "grep -aq {} /var/lib/receiver/payload"
          for needle in [
              "node_cpu_seconds_total",
              "tender_stack_healthy",
              "electrs_",
              "vss-server",
              "esplora",
              "regtest-test",
          ]:
              receiver.wait_until_succeeds(pushed.format(needle), timeout=90)
          targets = json.loads(server.succeed("curl -sSf http://127.0.0.1:8429/api/v1/targets"))["data"]["activeTargets"]
          health = {t["labels"]["job"]: t["health"] for t in targets}
          assert health == {"node": "up", "vss-server": "up", "esplora": "up"}, targets
          assert server.succeed("stat -c %a /var/lib/private/tender-stack-vmagent").strip() == "700"
          seen = requests()
          assert {r["status"] for r in seen} == {204, 503} and all(r["bytes"] > 0 for r in seen), seen
          refused = {r["sha256"] for r in seen if r["status"] == 503}
          retry(lambda _: refused <= {r["sha256"] for r in requests() if r["status"] == 204})
          receiver.fail(f"grep -aq {node_id} /var/lib/receiver/payload")
          for header in ["", "-H 'Authorization: Bearer wrong'"]:
              code = receiver.succeed(
                  f"curl -s -o /dev/null -w '%{{http_code}}' --resolve ${collectorFqdn}:8428:127.0.0.1 {header} --data x https://${collectorFqdn}:8428/api/v1/write"
              )
              assert code == "401", (header, code)

      with subtest("nothing answers another host"):
          receiver.succeed("ping -c1 server")
          for port in [9100, 8429, 4228]:
              server.succeed(f"ss -Htln sport = {port} | grep -q ' 127.0.0.1:{port} '")
              receiver.fail(f"curl -s --max-time 5 http://server:{port}/metrics")

      with subtest("the token is in no unit, argument, config or log"):
          pid = server.succeed("systemctl show -P MainPID tender-stack-vmagent.service").strip()
          cmdline = server.succeed(f"tr '\\0' '\\n' < /proc/{pid}/cmdline").splitlines()
          assert "-remoteWrite.url=https://${collectorFqdn}:8428/api/v1/write" in cmdline, cmdline
          assert not any("tlsInsecureSkipVerify" in a for a in cmdline), cmdline
          config = next(a.split("=", 1)[1] for a in cmdline if a.startswith("-promscrape.config="))
          assert config.endswith("-promscrape.yml"), config
          server.succeed("logger -t metrics-test scanner-self-test && journalctl --sync")

          def scanned():
              return {
                  "units": server.succeed("find -L /etc/systemd/system -type f -exec cat {} +"),
                  "cmdline": "\n".join(cmdline),
                  "config": server.succeed(f"cat {config}"),
                  "journal": server.succeed("journalctl --no-pager"),
              }

          def holding(needle, sources):
              return sorted(name for name, text in sources.items() if needle in text)

          sources = scanned()
          for needle, source in [
              ("tender-stack-vmagent", "units"),
              ("scanner-self-test", "journal"),
              ("-remoteWrite.bearerTokenFile", "cmdline"),
              ("regtest-test", "config"),
          ]:
              assert source in holding(needle, sources), (needle, source)
          assert holding(token, sources) == [], holding(token, sources)

      with subtest("the units' exposure"):
          for unit, threshold in [("tender-stack-node-exporter.service", 14), ("tender-stack-vmagent.service", 12)]:
              print(server.succeed(f"systemd-analyze security --no-pager --threshold={threshold} {shlex.quote(unit)}"))

      with subtest("node_exporter recovers when its non-loopback address appears after boot"):
          lateBind.wait_for_unit("multi-user.target")
          lateBind.wait_until_succeeds(
              "[ \"$(systemctl show -P SubState tender-stack-node-exporter.service)\" = auto-restart ]",
              timeout=30,
          )
          state = lateBind.succeed(
              "systemctl show -P ActiveState -P SubState tender-stack-node-exporter.service"
          ).splitlines()
          assert state == ["activating", "auto-restart"], state
          journal = lateBind.succeed("journalctl -u tender-stack-node-exporter.service --no-pager")
          assert "cannot assign requested address" in journal, journal

          lateBind.succeed(
              "ip link add dummy0 type dummy"
              " && ip addr add 192.0.2.21/24 dev dummy0"
              " && ip link set dummy0 up"
          )
          lateBind.wait_until_succeeds("systemctl is-active tender-stack-node-exporter.service", timeout=30)
          lateBind.wait_for_open_port(9100, addr="192.0.2.21")
          recovered = lateBind.succeed(
              "systemctl show -P ActiveState -P SubState -P NRestarts tender-stack-node-exporter.service"
          ).splitlines()
          assert recovered[0] == "active" and recovered[1] == "running" and int(recovered[2]) >= 1, recovered
          body = lateBind.succeed("curl -sSf http://192.0.2.21:9100/metrics")
          assert "node_cpu_seconds_total" in body, body
    '';
}
