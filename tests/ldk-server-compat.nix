# Spec: specs/ldk-server-fork.md: empirically pins cross-build (fork/upstream) and downgrade (tender-lsp-6-coins-2 to tender-lsp-3) behaviour on funded-channel state directories.
{
  bitcoindModule,
  fork,
  upstream,
  previous,
}:
let
  nodesSpec = {
    peer = upstream;
    fork-src-1 = fork;
    fork-src-2 = fork;
    upstream-src = upstream;
    fork-to-upstream = upstream;
    upstream-to-fork = fork;
    fork-downgrade = previous;
  };
in
{
  name = "ldk-server-compat";

  nodes.server =
    {
      lib,
      pkgs,
      ...
    }:
    {
      imports = [ bitcoindModule ];
      services.tender-stack.bitcoind.regtest.enable = true;
      virtualisation.memorySize = 2048;

      systemd.services = lib.mapAttrs' (
        name: pkg:
        lib.nameValuePair "ldk-${name}" {
          serviceConfig = {
            Type = "notify";
            ExecStart = "${lib.getExe pkg} /var/lib/ldk-${name}/config.toml";
            StateDirectory = "ldk-${name}";
            TimeoutStartSec = 60;
          };
        }
      ) nodesSpec;

      environment.systemPackages = [
        pkgs.sqlite
      ]
      ++ lib.mapAttrsToList (
        name: pkg:
        pkgs.writeShellScriptBin "ldk-${name}" ''
          exec ${pkg}/bin/ldk-server-cli --config /var/lib/ldk-${name}/config.toml "$@"
        ''
      ) nodesSpec;
    };

  testScript = ''
    import json

    ports = {
        "peer": (29735, 23536),
        "fork-src-1": (29736, 23537),
        "fork-src-2": (29737, 23538),
        "upstream-src": (29738, 23539),
        "fork-to-upstream": (29739, 23540),
        "upstream-to-fork": (29740, 23541),
        "fork-downgrade": (29741, 23542),
    }

    lsps2_section = """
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
    existing_client_buys = "splice_or_fail"
    """

    def call(cli, args):
        return json.loads(server.succeed(f"{cli} {args}"))

    def write_config(name, with_lsps2):
        p2p, grpc = ports[name]
        user, secret = server.succeed("cat /run/bitcoind-regtest/cookie").strip().split(":", 1)
        extra = lsps2_section if with_lsps2 else ""
        config = f"""
    [node]
    network = "regtest"
    listening_addresses = ["127.0.0.1:{p2p}"]
    grpc_service_address = "127.0.0.1:{grpc}"
    enable_zero_fee_commitments = true
    [storage.disk]
    dir_path = "/var/lib/ldk-{name}"
    [log]
    level = "Info"
    log_to_file = false
    [bitcoind]
    rpc_address = "127.0.0.1:18443"
    rpc_user = "{user}"
    rpc_password = "{secret}"
    {extra}
    """
        server.succeed(f"mkdir -p /var/lib/ldk-{name} && cat > /var/lib/ldk-{name}/config.toml << 'EOF'\n{config}\nEOF")

    def mine(n, address=None):
        target = f"generatetoaddress {n} {address}" if address else f"generatetodescriptor {n} 'raw(51)'"
        server.succeed(f"bitcoin-cli-regtest {target}")

    def channels(cli):
        return call(cli, "list-channels")["channels"]

    def db_path(name):
        return f"/var/lib/ldk-{name}/regtest/ldk_node_data.sqlite"

    def header_versions(name):
        """SQLite file format write/read versions at bytes 18-19: (1, 1) rollback, (2, 2) WAL."""
        return tuple(int(x) for x in server.succeed(f"od -An -tu1 -j18 -N2 {db_path(name)}").split())

    def synced(cli):
        now = int(server.succeed("date +%s"))
        server.wait_until_succeeds(
            f"[ $({cli} get-node-info | grep -o '\"latest_onchain_wallet_sync_timestamp\": [0-9]*' | grep -o '[0-9]*$') -gt {now} ]",
            timeout=120,
        )

    def node_state(cli):
        balances = call(cli, "get-balances")
        return {
            "node_id": call(cli, "get-node-info")["node_id"],
            "channels": sorted(
                (c["channel_id"], c["counterparty_node_id"], c["channel_value_sats"], c["outbound_capacity_msat"], c["inbound_capacity_msat"], c["is_usable"])
                for c in channels(cli)
            ),
            "onchain": balances["total_onchain_balance_sats"],
            "lightning": balances["total_lightning_balance_sats"],
        }

    def pay_peer(sender_cli, amount_msat, desc):
        invoice = call("ldk-peer", f"bolt11-receive -d {desc} {amount_msat}msat")["invoice"]
        payment = call(sender_cli, f"bolt11-send {invoice}")["payment_id"]
        def settled(_):
            status = call(sender_cli, f"get-payment-details {payment}")["payment"]["status"]
            return status in ("SUCCEEDED", "FAILED")
        retry(settled, timeout_seconds=120)
        return call(sender_cli, f"get-payment-details {payment}")["payment"]["status"]

    def prepare_source(name, with_lsps2, expected_header):
        write_config(name, with_lsps2=with_lsps2)
        server.succeed(f"systemctl start ldk-{name}")
        mine(1, call(f"ldk-{name}", "onchain-receive")["address"])
        mine(101)
        server.wait_until_succeeds(f"ldk-{name} get-balances | grep -q '\"spendable_onchain_balance_sats\": [1-9]'", timeout=120)
        server.succeed(f"ldk-{name} open-channel {peer_id} 127.0.0.1:29735 1000000sat")
        retry(lambda _: [c.get("funding_txo") is not None for c in channels(f"ldk-{name}")] == [True], timeout_seconds=60)
        [opened] = channels(f"ldk-{name}")
        server.wait_until_succeeds(f"bitcoin-cli-regtest getmempoolentry {opened['funding_txo']['txid']}", timeout=60)
        mine(6)
        server.wait_until_succeeds(f"ldk-{name} list-channels | grep -q '\"is_usable\": true'", timeout=120)
        assert pay_peer(f"ldk-{name}", 10000000, f"{name}-init") == "SUCCEEDED"
        synced(f"ldk-{name}")
        state = node_state(f"ldk-{name}")
        assert header_versions(name) == expected_header, header_versions(name)
        if expected_header == (2, 2):
            server.succeed(f"test -f {db_path(name)}-wal && test -f {db_path(name)}-shm")
        else:
            server.succeed(f"test ! -e {db_path(name)}-wal && test ! -e {db_path(name)}-shm")
        server.succeed(f"systemctl stop ldk-{name}")
        assert header_versions(name) == expected_header, header_versions(name)
        server.succeed(f"test ! -e {db_path(name)}-wal && test ! -e {db_path(name)}-shm")
        return state

    def copy_state(src, dst):
        server.succeed(f"rm -rf /var/lib/ldk-{dst} && cp -a /var/lib/ldk-{src} /var/lib/ldk-{dst} && rm -f /var/lib/ldk-{dst}/config.toml")

    def verify_transition(name, with_lsps2, expected_rev, expected_state, expected_header):
        write_config(name, with_lsps2=with_lsps2)
        server.succeed(f"systemctl start ldk-{name}")
        server.succeed(f"journalctl -u ldk-{name} -o cat | grep -F 'Starting ldk-server version 0.1.0 ({expected_rev})'")
        assert header_versions(name) == expected_header, header_versions(name)
        if expected_header == (2, 2):
            server.succeed(f"test -f {db_path(name)}-wal && test -f {db_path(name)}-shm")
        retry(lambda _: all(c["is_usable"] for c in channels(f"ldk-{name}")), timeout_seconds=120)
        synced(f"ldk-{name}")
        after = node_state(f"ldk-{name}")
        assert after == expected_state, (expected_state, after)
        assert pay_peer(f"ldk-{name}", 5000000, f"after-{name}") == "SUCCEEDED"
        expected_outbound = expected_state["channels"][0][3] - 5000000
        retry(lambda _: [c["outbound_capacity_msat"] for c in channels(f"ldk-{name}")] == [expected_outbound], timeout_seconds=60)
        server.succeed(f"systemctl stop ldk-{name}")
        assert header_versions(name) == expected_header, header_versions(name)
        server.succeed(f"test ! -e {db_path(name)}-wal && test ! -e {db_path(name)}-shm")
        integrity = server.succeed(f"sqlite3 -readonly 'file:{db_path(name)}?immutable=1' 'PRAGMA integrity_check;'").strip()
        assert integrity == "ok", integrity

    server.wait_for_unit("bitcoind-regtest.service")
    server.wait_for_file("/run/bitcoind-regtest/cookie")
    mine(101)

    write_config("peer", with_lsps2=False)
    server.succeed("systemctl start ldk-peer")
    peer_id = call("ldk-peer", "get-node-info")["node_id"]

    with subtest("prepare funded source state directories"):
        fork_state_1 = prepare_source("fork-src-1", with_lsps2=True, expected_header=(2, 2))
        fork_state_2 = prepare_source("fork-src-2", with_lsps2=True, expected_header=(2, 2))
        upstream_state = prepare_source("upstream-src", with_lsps2=False, expected_header=(1, 1))

    with subtest("fork (tender-lsp-6-coins-2, WAL) -> upstream (fa329db) preserves state and keeps WAL header"):
        copy_state("fork-src-1", "fork-to-upstream")
        verify_transition("fork-to-upstream", with_lsps2=False, expected_rev="${upstream.src.rev}", expected_state=fork_state_1, expected_header=(2, 2))

    with subtest("upstream (fa329db, rollback) -> fork (tender-lsp-6-coins-2, WAL) upgrades to WAL and preserves state"):
        copy_state("upstream-src", "upstream-to-fork")
        verify_transition("upstream-to-fork", with_lsps2=True, expected_rev="${fork.src.rev}", expected_state=upstream_state, expected_header=(2, 2))

    with subtest("downgrade fork (tender-lsp-6-coins-2, WAL) -> previous (tender-lsp-3) preserves state and keeps WAL header"):
        copy_state("fork-src-2", "fork-downgrade")
        verify_transition("fork-downgrade", with_lsps2=True, expected_rev="${previous.src.rev}", expected_state=fork_state_2, expected_header=(2, 2))
  '';
}
