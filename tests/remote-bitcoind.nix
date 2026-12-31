# Spec: specs/architecture.md: Remote bitcoind across services: esplora and fulcrum over IPv6 RPC, ldk-server over IPv4 RPC, and rgs over IPv4 REST.
{ module }:
let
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

  esploraCalls = [
    "estimatesmartfee"
    "getbestblockhash"
    "getblock"
    "getblockchaininfo"
    "getblockhash"
    "getblockheader"
    "getnetworkinfo"
    "getrawmempool"
    "getrawtransaction"
    "sendrawtransaction"
    "submitpackage"
    "uptime"
  ];

  fulcrumCalls = [
    "estimatesmartfee"
    "getblock"
    "getblockchaininfo"
    "getblockhash"
    "getblockheader"
    "getmempoolinfo"
    "getnetworkinfo"
    "getrawmempool"
    "getrawtransaction"
    "getzmqnotifications"
    "help"
    "sendrawtransaction"
    "submitpackage"
    "uptime"
  ];

  ldkCalls = [
    "estimatesmartfee"
    "getblock"
    "getblockchaininfo"
    "getblockhash"
    "getblockheader"
    "getmempoolentry"
    "getmempoolinfo"
    "getnetworkinfo"
    "getrawmempool"
    "getrawtransaction"
    "gettxout"
    "sendrawtransaction"
    "submitpackage"
  ];

  secrets = {
    esplora = "remote-esplora-test-secret-alpha";
    fulcrum = "remote-fulcrum-test-secret-beta";
    ldk = "remote-ldk-test-secret-gamma";
  };
in
{
  name = "remote-bitcoind";

  nodes = {
    chain =
      {
        config,
        lib,
        nodes,
        pkgs,
        ...
      }:
      let
        bitcoind = config.services.bitcoind.regtest;
        inherit (config.services.tender-stack.bitcoind.regtest) rpc;
        bitcoin-cli = pkgs.writeShellScript "bitcoin-cli" ''
          exec ${bitcoind.package}/bin/bitcoin-cli -rpccookiefile=${rpc.cookieFile} "$@"
        '';
      in
      {
        imports = [ module ];
        virtualisation.vlans = [ 1 ];
        networking = {
          interfaces.eth1.ipv6.addresses = [
            {
              address = "fd00:1::1";
              prefixLength = 64;
            }
          ];
          firewall.interfaces.eth1.allowedTCPPorts = [
            18443
            clnNodes.alice.port
          ];
        };
        services.tender-stack.bitcoind.regtest = {
          enable = true;
          rest.enable = true;
          txindex = true;
          rpc = {
            bind = [
              "0.0.0.0"
              "::"
            ];
            allowFrom = [
              nodes.services.networking.primaryIPAddress
              "fd00:1::2"
            ];
            users = {
              esplora-remote = {
                passwordFile = "/run/secrets/esplora-rpc-password";
                calls = esploraCalls;
              };
              fulcrum-remote = {
                passwordFile = "/run/secrets/fulcrum-rpc-password";
                calls = fulcrumCalls;
              };
              ldk-remote = {
                passwordFile = "/run/secrets/ldk-rpc-password";
                calls = ldkCalls;
              };
            };
          };
        };
        systemd.services = {
          bitcoind-regtest.wantedBy = lib.mkForce [ ];
        }
        // lib.mapAttrs' (
          name: node:
          lib.nameValuePair "cln-${name}" {
            wantedBy = lib.mkForce [ ];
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
                "--addr=${if name == "alice" then "0.0.0.0" else "127.0.0.1"}:${toString node.port}"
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
        ];
      };

    services =
      {
        lib,
        nodes,
        pkgs,
        ...
      }:
      {
        imports = [ module ];
        virtualisation = {
          vlans = [ 1 ];
          memorySize = 2048;
          # electrs, Fulcrum, and PostgreSQL outgrow the default 1 GiB.
          diskSize = 4096;
        };
        networking.interfaces.eth1.ipv6.addresses = [
          {
            address = "fd00:1::2";
            prefixLength = 64;
          }
        ];
        services.tender-stack = {
          esplora.regtest = {
            enable = true;
            bitcoind.remote = {
              address = "fd00:1::1";
              port = 18443;
              user = "esplora-remote";
              passwordFile = "/run/secrets/esplora-rpc-password";
            };
          };
          fulcrum.regtest = {
            enable = true;
            bitcoind.remote = {
              address = "fd00:1::1";
              port = 18443;
              user = "fulcrum-remote";
              passwordFile = "/run/secrets/fulcrum-rpc-password";
            };
          };
          ldk-server.regtest = {
            enable = true;
            rpc.passwordFile = "/run/secrets/ldk-rpc-password";
            bitcoind.remote = {
              address = nodes.chain.networking.primaryIPAddress;
              port = 18443;
              user = "ldk-remote";
            };
          };
          rgs.regtest = {
            enable = true;
            peers = [
              "${clnNodes.alice.id}@${nodes.chain.networking.primaryIPAddress}:${toString clnNodes.alice.port}"
            ];
            bitcoind.remote = {
              address = nodes.chain.networking.primaryIPAddress;
              port = 18443;
            };
          };
        };
        systemd.services = {
          esplora-regtest.wantedBy = lib.mkForce [ ];
          fulcrum-regtest.wantedBy = lib.mkForce [ ];
          ldk-server-regtest.wantedBy = lib.mkForce [ ];
          rgs-regtest.wantedBy = lib.mkForce [ ];
        };
        environment.systemPackages = [
          pkgs.curl
          pkgs.iproute2
          pkgs.jq
          pkgs.python3
          pkgs.xxd
        ]
        ++ nodes.services.systemd.services.rgs-regtest-postgresql.path;
      };
  };

  testScript = ''
    import json
    import re
    import shlex

    # ldk-node's zero-fee-commitment probe (lightningdevkit/ldk-node 09dc294 src/chain/mod.rs:42-54, MIT or Apache-2.0).
    PROBE = [
        "0300000000010160d0cdb72f2ddf719f40ca32f44614c67577fc75996140544003915683c34a310000000000fdffffff0201000000000000000451024e73876100000000000022512042731375894dad3b25092cd0f713dc5bee4a71e30a95e1db3d880906d7eba1fa01409327942924218e4eb1635a7cce6706fcb37b8bbb61a2f0b863573566814e09419a3501e02252043bb237d479304632282fe9159db9e9a6ae6ec5bedea9f0f115a97b0e00",
        "0300000000010296f6d302603c6f515582462aa25403eb7651b8184e992b3c20cbc6fa935f019a0000000000ffffffff96f6d302603c6f515582462aa25403eb7651b8184e992b3c20cbc6fa935f019a0100000000fdffffff015660000000000000225120ac18cd599a1be003595854e2eeec18dbe1c92d04b0ba05812d04445e3fcf16bc0001401462a35808d77a164f0a23a84c4721d1545befd09ad19945bb8aa0ea5576953a9699038725f944b1bc429942ef47e6504a554babf022cb15db53be2d8c1dbfe5a97b0e00",
    ]

    secret_map = {
        "esplora": ${builtins.toJSON secrets.esplora},
        "fulcrum": ${builtins.toJSON secrets.fulcrum},
        "ldk": ${builtins.toJSON secrets.ldk},
    }

    for machine in (chain, services):
        machine.wait_for_unit("network.target")
        machine.succeed("mkdir -p /run/secrets && chmod 0700 /run/secrets")
        for name, value in secret_map.items():
            machine.succeed(
                f"umask 077 && printf '%s\n' {shlex.quote(value)} > /run/secrets/{name}-rpc-password"
            )

    assert services.succeed("systemctl show -P LoadState bitcoind-regtest.service").strip() == "not-found"
    assert services.succeed("systemctl show -P LoadState ldk-server-regtest-rpc-password.service").strip() == "not-found"

    chain.succeed("systemctl start bitcoind-regtest.service")
    chain.wait_for_unit("bitcoind-regtest.service")
    chain.succeed("systemctl start cln-alice.service cln-bob.service")
    chain.wait_until_succeeds("lightning-cli --network=regtest --lightning-dir=/var/lib/cln-alice getinfo")
    chain.wait_until_succeeds("lightning-cli --network=regtest --lightning-dir=/var/lib/cln-bob getinfo")

    btc = "runuser -u bitcoind-regtest -- bitcoin-cli -regtest -rpccookiefile=/run/bitcoind-regtest/cookie"

    def btc_cli(*args):
        return chain.succeed(btc + " " + " ".join(shlex.quote(a) for a in args)).strip()

    # Anyone-can-spend P2WSH(OP_TRUE): bitcoind is built without a wallet.
    spend_address = json.loads(btc_cli("decodescript", "51"))["segwit"]["address"]

    def spend(outpoints, outputs, version=2):
        unsigned = btc_cli("createrawtransaction", json.dumps(outpoints), json.dumps(outputs))
        if version != 2:
            unsigned = version.to_bytes(4, "little").hex() + unsigned[8:]
        return unsigned[:8] + "0001" + unsigned[8:-8] + "010151" * len(outpoints) + unsigned[-8:]

    def txid(raw):
        return json.loads(btc_cli("decoderawtransaction", raw))["txid"]

    def cli(node, command):
        return json.loads(chain.succeed(f"lightning-cli --network=regtest --lightning-dir=/var/lib/cln-{node} {command}"))

    alice_address = cli("alice", "newaddr bech32")["bech32"]
    btc_cli("generatetoaddress", "1", alice_address)
    spend_blocks = json.loads(btc_cli("generatetoaddress", "3", spend_address))
    btc_cli("generatetoaddress", "97", alice_address)
    chain.wait_until_succeeds(
        "lightning-cli --network=regtest --lightning-dir=/var/lib/cln-alice getinfo | grep -q '\"blockheight\": 101'"
    )
    cli("alice", "connect ${clnNodes.bob.id}@127.0.0.1:${toString clnNodes.bob.port}")
    cli("alice", "-k fundchannel id=${clnNodes.bob.id} amount=1000000 announce=true")
    btc_cli("generatetoaddress", "6", alice_address)

    cb_esplora, cb_fulcrum, cb_pkg = [
        json.loads(btc_cli("getblock", h))["tx"][0] for h in spend_blocks
    ]

    best_hash = chain.succeed(f"{btc} getbestblockhash").strip()
    block1_hash = chain.succeed(f"{btc} getblockhash 1").strip()
    coinbase = json.loads(chain.succeed(f"{btc} getblock {block1_hash}"))["tx"][0]
    coinbase_hex = chain.succeed(f"{btc} getrawtransaction {coinbase} false {block1_hash}").strip()

    services.wait_until_succeeds("ping -6 -c1 fd00:1::1", timeout=30)
    services.succeed(
        "systemctl start esplora-regtest.service fulcrum-regtest.service ldk-server-regtest.service rgs-regtest.service"
    )

    with subtest("esplora over IPv6 remote RPC"):
        services.wait_for_open_port(3002)
        retry(lambda _: services.execute("curl -sSf http://127.0.0.1:3002/blocks/tip/height")[1].strip() == "107")
        assert services.succeed("curl -sSf http://127.0.0.1:3002/blocks/tip/hash").strip() == best_hash
        assert services.succeed(f"curl -sSf http://127.0.0.1:3002/tx/{coinbase}/hex").strip() == coinbase_hex
        services.succeed("curl -sSf http://127.0.0.1:3002/fee-estimates")
        probe_out = services.succeed(
            "curl -sS -w '\\n%{http_code}' -H 'Content-Type: application/json' "
            f"--data-binary {shlex.quote(json.dumps(PROBE))} http://127.0.0.1:3002/txs/package"
        )
        body, code = probe_out.rsplit("\n", 1)
        assert code == "200" and json.loads(body)["package_msg"] == "transaction failed", probe_out
        esplora_tx = spend([{"txid": cb_esplora, "vout": 0}], {spend_address: 49.9999})
        esplora_txid = txid(esplora_tx)
        tx_out = services.succeed(
            "curl -sS -w '\\n%{http_code}' "
            f"--data-binary {shlex.quote(esplora_tx)} http://127.0.0.1:3002/tx"
        )
        tx_body, tx_code = tx_out.rsplit("\n", 1)
        assert tx_code == "200" and tx_body == esplora_txid, tx_out
        assert json.loads(btc_cli("getmempoolentry", esplora_txid))["vsize"] > 0
        assert services.succeed("stat -c %a /run/esplora-regtest").strip() == "700"
        assert services.succeed("stat -c %a /run/esplora-regtest/regtest/.cookie").strip() == "600"

    def electrum(method, params=None, protocol=None):
        reqs = []
        if protocol is not None:
            reqs.append(json.dumps({"id": 0, "method": "server.version", "params": ["test", protocol]}) + "\n")
        reqs.append(json.dumps({"id": 1, "method": method, "params": params or []}) + "\n")
        py = (
            "import json, socket\n"
            "s = socket.create_connection(('127.0.0.1', 60401), timeout=5)\n"
            "f = s.makefile('r')\n"
            "replies = []\n"
            f"for r in {reqs!r}:\n"
            "    s.sendall(r.encode())\n"
            "    replies.append(json.loads(f.readline()))\n"
            "s.close()\n"
            "print(json.dumps(replies))\n"
        )
        replies = json.loads(services.succeed(f"python3 -c {shlex.quote(py)}"))
        if protocol is not None:
            ver = replies[0]
            assert ver.get("error") is None and ver["result"][1] == protocol, ver
        res = replies[-1]
        assert res.get("error") is None, res
        return res["result"]

    with subtest("fulcrum over IPv6 remote RPC"):
        services.wait_for_open_port(60401)

        tip = electrum("blockchain.headers.subscribe")
        assert tip["height"] == 107, tip
        assert electrum("blockchain.transaction.get", [coinbase]) == coinbase_hex
        assert electrum("blockchain.estimatefee", [6]) is not None
        assert isinstance(electrum("mempool.get_fee_histogram"), list)

        fulcrum_tx = spend([{"txid": cb_fulcrum, "vout": 0}], {spend_address: 49.9999})
        fulcrum_txid = txid(fulcrum_tx)
        assert electrum("blockchain.transaction.broadcast", [fulcrum_tx], protocol="1.6") == fulcrum_txid
        assert json.loads(btc_cli("getmempoolentry", fulcrum_txid))["vsize"] > 0

        # Zero-fee v3 parent requires submitpackage; sendrawtransaction would reject it.
        pkg_parent = spend([{"txid": cb_pkg, "vout": 0}], {spend_address: 50}, version=3)
        pkg_parent_txid = txid(pkg_parent)
        pkg_child = spend([{"txid": pkg_parent_txid, "vout": 0}], {spend_address: 49.9999}, version=3)
        pkg_child_txid = txid(pkg_child)
        pkg_res = electrum(
            "blockchain.transaction.broadcast_package",
            [[pkg_parent, pkg_child], True],
            protocol="1.6",
        )
        assert pkg_res["package_msg"] == "success", pkg_res
        assert json.loads(btc_cli("getmempoolentry", pkg_parent_txid))["vsize"] > 0
        assert json.loads(btc_cli("getmempoolentry", pkg_child_txid))["vsize"] > 0

    with subtest("ldk-server over IPv4 remote RPC"):
        services.wait_for_unit("ldk-server-regtest.service")

        def ldk_synced(_):
            rc, out = services.execute("ldk-server-cli-regtest get-node-info")
            if rc != 0:
                return False
            info = json.loads(out)
            return info["current_best_block"]["height"] == 107

        retry(ldk_synced)

    with subtest("rgs over IPv4 remote REST"):
        services.wait_until_succeeds("journalctl -u rgs-regtest | grep -q 'Sleeping until next snapshot capture'", timeout=600)
        psql = "runuser -u rgs-regtest-postgresql -- psql --host=/run/rgs-regtest-postgresql --dbname=rgs-regtest --tuples-only --no-align"
        assert services.succeed(f"{psql} --command='SELECT count(*) FROM channel_announcements'").strip() == "1"
        services.wait_for_open_port(18011)
        header = services.succeed("curl -sSf http://127.0.0.1:18011/snapshot/v2/0 | head -c 4 | xxd -p").strip()
        assert header == "4c444b02", header

    with subtest("no secrets in unit scripts, configs, unit files, or argv"):
        units = ["esplora-regtest", "fulcrum-regtest", "ldk-server-regtest", "rgs-regtest"]
        ps_out = services.succeed("ps auxww")
        for secret in secret_map.values():
            assert secret not in ps_out, "secret leaked in ps auxww"

        def scan_paths(paths):
            scanner = (
                "import json, pathlib, re, sys\n"
                "queue = list(json.loads(sys.argv[1]))\n"
                "secrets = [s.encode() for s in json.loads(sys.argv[2])]\n"
                "seen = set()\n"
                "scanned = []\n"
                "hits = set()\n"
                "pat = re.compile(rb'/nix/store/[^\\s\"\\x27;]+\\.(?:conf|toml)')\n"
                "while queue:\n"
                "    raw = queue.pop(0)\n"
                "    if raw in seen:\n"
                "        continue\n"
                "    seen.add(raw)\n"
                "    p = pathlib.Path(raw)\n"
                "    if not p.is_file():\n"
                "        continue\n"
                "    data = p.read_bytes()\n"
                "    if data[:4] == b'\\x7fELF':\n"
                "        continue\n"
                "    scanned.append(raw)\n"
                "    for s in secrets:\n"
                "        if s in data:\n"
                "            hits.add(s.decode())\n"
                "    for m in pat.findall(data):\n"
                "        ref = m.decode()\n"
                "        if ref not in seen:\n"
                "            queue.append(ref)\n"
                "print(json.dumps({'scanned': sorted(scanned), 'hits': sorted(hits)}))\n"
            )
            out = services.succeed(
                f"python3 -c {shlex.quote(scanner)} {shlex.quote(json.dumps(sorted(paths)))} "
                f"{shlex.quote(json.dumps(list(secret_map.values())))}"
            )
            return json.loads(out)

        services.succeed(f"printf '%s' {shlex.quote(secret_map['esplora'])} > /tmp/leak-sentinel")
        sentinel = scan_paths(["/tmp/leak-sentinel"])
        services.succeed("rm -f /tmp/leak-sentinel")
        assert sentinel["hits"] == [secret_map["esplora"]], sentinel

        store_paths = set()
        for unit in units:
            unit_text = services.succeed(f"systemctl cat {unit}.service")
            pid = services.succeed(f"systemctl show -P MainPID {unit}.service").strip()
            cmdline = services.succeed(f"tr '\\0' ' ' < /proc/{pid}/cmdline")
            for secret in secret_map.values():
                assert secret not in unit_text, unit
                assert secret not in cmdline, unit
            for field in ("ExecStart", "ExecStartPre"):
                raw = services.succeed(f"systemctl show -P {field} {unit}.service")
                store_paths.update(re.findall(r"/nix/store/[^\s;\"']+", raw))
            store_paths.update(re.findall(r"/nix/store/[^\s;\"']+", unit_text))

        services.succeed("journalctl --sync")
        journal_text = services.succeed("journalctl --no-pager")
        for secret in secret_map.values():
            assert secret not in journal_text, "secret appeared in journal"

        result = scan_paths(store_paths)
        assert result["hits"] == [], result
        scanned = result["scanned"]
        expected_suffixes = [
            "-esplora-regtest-remote-cookie",
            "-fulcrum-regtest-start",
            "-fulcrum-regtest.conf",
            "-ldk-server-regtest-start",
            "-ldk-server-regtest.toml",
        ]
        for suffix in expected_suffixes:
            assert any(p.endswith(suffix) for p in scanned), (suffix, scanned)

    with subtest("empty rpc-password credential fails clearly"):
        services.succeed("rm -rf /tmp/empty-cred && mkdir -p /tmp/empty-cred/rt && : > /tmp/empty-cred/rpc-password && chmod 600 /tmp/empty-cred/rpc-password")
        for suffix in (
            "-esplora-regtest-remote-cookie",
            "-fulcrum-regtest-start",
            "-ldk-server-regtest-start",
        ):
            wrapper = next(p for p in scanned if p.endswith(suffix))
            rc, out = services.execute(
                f"CREDENTIALS_DIRECTORY=/tmp/empty-cred RUNTIME_DIRECTORY=/tmp/empty-cred/rt {shlex.quote(wrapper)} 2>&1"
            )
            assert rc != 0 and "rpc-password credential is empty" in out, (suffix, rc, out)
        services.succeed("rm -rf /tmp/empty-cred")

    with subtest("remote RPC auth and whitelist refusals"):
        def rpc_status(user, password, method):
            payload = json.dumps({"jsonrpc": "1.0", "id": "t", "method": method, "params": []})
            cfg = f'user = "{user}:{password}"\n'
            return services.succeed(
                f"printf %s {shlex.quote(cfg)} | "
                "curl -sS -o /dev/null -w '%{http_code}' --config - "
                f"-H 'Content-Type: text/plain' --data-binary {shlex.quote(payload)} "
                "http://[fd00:1::1]:18443/"
            ).strip()

        assert rpc_status("esplora-remote", secret_map["esplora"], "stop") == "403"
        assert rpc_status("fulcrum-remote", secret_map["fulcrum"], "stop") == "403"
        assert rpc_status("esplora-remote", "wrong-password", "getblockchaininfo") == "401"
        assert chain.succeed("systemctl is-active bitcoind-regtest.service").strip() == "active"

    with subtest("remote bitcoind outage and live recovery"):
        stay_up = ["esplora-regtest", "fulcrum-regtest", "rgs-regtest"]
        pids = {
            u: services.succeed(f"systemctl show -P MainPID {u}.service").strip()
            for u in stay_up + ["ldk-server-regtest"]
        }

        chain.succeed("systemctl stop bitcoind-regtest.service")
        # Past Esplora's 5 s poll / 3 s retry and Fulcrum's 5 s reconnect.
        services.sleep(10)

        for u in stay_up + ["ldk-server-regtest"]:
            assert services.succeed(f"systemctl is-active {u}.service").strip() == "active", u
            assert services.succeed(f"systemctl show -P MainPID {u}.service").strip() == pids[u], u
            assert services.succeed(f"systemctl show -P NRestarts {u}.service").strip() == "0", u
        assert services.succeed("systemctl --failed --no-legend").strip() == ""

        services.succeed("systemctl stop ldk-server-regtest.service")
        rc, _ = services.execute("systemctl start ldk-server-regtest.service")
        assert rc != 0
        assert services.succeed("systemctl show -P ExecMainStatus ldk-server-regtest.service").strip() == "255"
        assert services.succeed("systemctl show -P SubState ldk-server-regtest.service").strip() == "auto-restart"

        chain.succeed("systemctl start bitcoind-regtest.service")
        chain.wait_for_unit("bitcoind-regtest.service")
        new_block = json.loads(btc_cli("generatetoaddress", "1", alice_address))[0]

        retry(lambda _: services.execute("curl -sSf http://127.0.0.1:3002/blocks/tip/height")[1].strip() == "108")
        assert services.succeed("curl -sSf http://127.0.0.1:3002/blocks/tip/hash").strip() == new_block

        def fulcrum_recovered(_):
            try:
                return electrum("blockchain.headers.subscribe")["height"] == 108
            except Exception:
                return False

        retry(fulcrum_recovered)

        for u in stay_up:
            assert services.succeed(f"systemctl is-active {u}.service").strip() == "active", u
            assert services.succeed(f"systemctl show -P MainPID {u}.service").strip() == pids[u], u
            assert services.succeed(f"systemctl show -P NRestarts {u}.service").strip() == "0", u

        def ldk_recovered(_):
            rc, out = services.execute("ldk-server-cli-regtest get-node-info")
            if rc != 0:
                return False
            return json.loads(out)["current_best_block"]["height"] == 108

        retry(ldk_recovered, timeout_seconds=90)
  '';
}
