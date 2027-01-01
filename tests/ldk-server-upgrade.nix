# Spec: specs/ldk-server-fork.md: the LSP's node moves from the previous build to the package on its state directory, keeping its channels, balances and routing.
{
  module,
  previous,
  package,
  upstream,
}:
let
  password = "test-only-password";

  # Test-only LDK Server nodes, on the previous build; the test writes each one's config.
  peers = [
    "client"
    "payer"
  ];
in
{
  name = "ldk-server-upgrade";

  nodes.server =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    {
      imports = [ module ];
      options.test.useUpstream = lib.mkOption {
        type = lib.types.bool;
        default = false;
      };
      config = {
        services.tender-stack.ldk-server.regtest = {
          enable = true;
          # Base config runs package so server.crash()/start() boots the upgraded build directly onto the WAL database.
          package = if config.test.useUpstream then upstream else package;
          rpc.passwordFile = "/etc/ldk-server-regtest-rpc-password";
          # LSPS2 schedule (specs/ldk-server-fork.md).
          lsps2 = lib.mkIf (!config.test.useUpstream) {
            enable = true;
            openingFeePpm = 10000;
            minOpeningFeeMsat = 0;
            minPaymentSizeMsat = 1010102;
            maxPaymentSizeMsat = 250000000;
            overProvisioningPpm = 1000000;
          };
        };
        specialisation = {
          previous.configuration.services.tender-stack.ldk-server.regtest.package = lib.mkForce previous;
          upstream.configuration.test.useUpstream = true;
        };
        environment.etc."ldk-server-regtest-rpc-password".text = password;
        virtualisation.memorySize = 2048;

        systemd.services = lib.genAttrs (map (p: "ldk-${p}") peers) (name: {
          serviceConfig = {
            Type = "notify";
            ExecStart = "${lib.getExe previous} /var/lib/${name}/config.toml";
            StateDirectory = name;
          };
        });

        environment.systemPackages = [
          pkgs.sqlite
        ]
        ++ map (
          p:
          pkgs.writeShellScriptBin "ldk-${p}" ''
            exec ${previous}/bin/ldk-server-cli --config /var/lib/ldk-${p}/config.toml "$@"
          ''
        ) peers;
      };
    };

  testScript = ''
    import json
    import re

    lsp = "ldk-server-cli-regtest"
    unit = "ldk-server-regtest"
    state_dir = "/var/lib/ldk-server-regtest"
    marker = f"{state_dir}/.tender-stack-state-guard"
    db = f"{state_dir}/regtest/ldk_node_data.sqlite"
    wal = f"{db}-wal"
    shm = f"{db}-shm"
    ports = {"client": (29735, 23536), "payer": (29736, 23537)}

    def call(cli, args):
        return json.loads(server.succeed(f"{cli} {args}"))

    def start_peer(name, liquidity, node=""):
        p2p, grpc = ports[name]
        user, secret = server.succeed("cat /run/bitcoind-regtest/cookie").strip().split(":", 1)
        config = f"""
    [node]
    network = "regtest"
    listening_addresses = ["127.0.0.1:{p2p}"]
    grpc_service_address = "127.0.0.1:{grpc}"
    enable_zero_fee_commitments = true
    {node}
    [storage.disk]
    dir_path = "/var/lib/ldk-{name}"
    [log]
    level = "Info"
    log_to_file = false
    [bitcoind]
    rpc_address = "127.0.0.1:18443"
    rpc_user = "{user}"
    rpc_password = "{secret}"
    {liquidity}
    # The build's LSPS2 feature requires this section of every node.
    [liquidity.lsps2_service]
    advertise_service = false
    channel_opening_fee_ppm = 0
    channel_over_provisioning_ppm = 0
    min_channel_opening_fee_msat = 0
    min_channel_lifetime = 0
    max_client_to_self_delay = 0
    min_payment_size_msat = 0
    max_payment_size_msat = 0
    client_trusts_lsp = false
    disable_client_reserve = false
    existing_client_buys = "open"
    """
        server.succeed(f"mkdir -p /var/lib/ldk-{name} && cat > /var/lib/ldk-{name}/config.toml << 'EOF'\n{config}\nEOF")
        server.succeed(f"systemctl start ldk-{name}")

    def mine(n, address=None):
        target = f"generatetoaddress {n} {address}" if address else f"generatetodescriptor {n} 'raw(51)'"
        server.succeed(f"bitcoin-cli-regtest {target}")

    def channels(cli):
        return call(cli, "list-channels")["channels"]

    def header_versions():
        """SQLite file format write/read versions at bytes 18-19: (1, 1) rollback, (2, 2) WAL."""
        return tuple(int(x) for x in server.succeed(f"od -An -tu1 -j18 -N2 {db}").split())

    def outcome(payment):
        # Use get-payment-details rather than list-payments, which paginates at 50 entries.
        def settled(_):
            status = call("ldk-payer", f"get-payment-details {payment}")["payment"]["status"]
            return status in ("SUCCEEDED", "FAILED")

        retry(settled, timeout_seconds=120)
        return call("ldk-payer", f"get-payment-details {payment}")["payment"]["status"]

    def pay_client(amount_msat, desc):
        invoice = call("ldk-client", f"bolt11-receive -d {desc} {amount_msat}msat")["invoice"]
        assert outcome(call("ldk-payer", f"bolt11-send {invoice}")["payment_id"]) == "SUCCEEDED"

    def max_update_id(ch_prefix, peer_prefix):
        logs = server.succeed(f"journalctl -u {unit} -o cat")
        pattern = re.compile(
            rf"Applying update, bringing update_id from \d+ to (\d+) with \d+ change\(s\)\. \(ch:{ch_prefix} p:{peer_prefix}\)"
        )
        return max((int(m.group(1)) for m in pattern.finditer(logs)), default=0)

    def synced(cli):
        """Waits for the node's on-chain wallet to sync after now."""
        now = int(server.succeed("date +%s"))
        server.wait_until_succeeds(
            f"[ $({cli} get-node-info | grep -o '\"latest_onchain_wallet_sync_timestamp\": [0-9]*' | grep -o '[0-9]*$') -gt {now} ]",
            timeout=120,
        )

    def daemon():
        """The LSP's main PID and the binary it runs."""
        pid = server.succeed(f"systemctl show -P MainPID {unit}").strip()
        return pid, server.succeed(f"readlink /proc/{pid}/exe").strip()

    def state():
        """What the upgrade must keep: the LSP's channels and its balances."""
        balances = call(lsp, "get-balances")
        return {
            "channels": sorted(
                (c["channel_id"], c["counterparty_node_id"], c["channel_value_sats"], c["outbound_capacity_msat"], c["inbound_capacity_msat"], c["is_usable"])
                for c in channels(lsp)
            ),
            "onchain": balances["total_onchain_balance_sats"],
            "lightning": balances["total_lightning_balance_sats"],
        }

    server.wait_for_unit("bitcoind-regtest.service")
    server.wait_for_unit(f"{unit}.service")
    # Reset state created by the base package on boot before switching to previous.
    server.succeed(f"systemctl stop {unit} && find /var/lib/{unit} -mindepth 1 -delete")
    server.succeed("/run/booted-system/specialisation/previous/bin/switch-to-configuration test")
    server.succeed(f"systemctl start {unit}")
    server.wait_for_unit(f"{unit}.service")
    old_pid, exe = daemon()
    assert exe == "${previous}/bin/ldk-server", exe
    assert server.succeed(f"stat -c '%a %U' {marker}").split() == ["600", unit]
    assert server.succeed(f"cat {marker}") == "flavour=fork\ngeneration=3\n"
    mine(101)
    lsp_id = call(lsp, "get-node-info")["node_id"]

    client_liquidity = f"""
    [[liquidity.lsps_client]]
    node_pubkey = "{lsp_id}"
    address = "127.0.0.1:19735"
    trust_peer_0conf = true
    """
    # A first receive, with no coins to reserve for fee bumping.
    client_node = "anchor_per_channel_reserve_sats = 0"
    start_peer("client", client_liquidity, node=client_node)
    start_peer("payer", "")

    with subtest("on the previous build, a JIT receive opens the client's channel"):
        mine(1, call(lsp, "onchain-receive")["address"])
        mine(1, call("ldk-payer", "onchain-receive")["address"])
        mine(101)
        server.wait_until_succeeds(f"{lsp} get-balances | grep -q '\"spendable_onchain_balance_sats\": [1-9]'", timeout=120)
        server.wait_until_succeeds("ldk-payer get-balances | grep -q '\"spendable_onchain_balance_sats\": [1-9]'", timeout=120)
        server.succeed(f"ldk-payer open-channel {lsp_id} 127.0.0.1:19735 1000000sat")
        retry(lambda _: [c.get("funding_txo") is not None for c in channels("ldk-payer")] == [True], timeout_seconds=60)
        [opened] = channels("ldk-payer")
        server.wait_until_succeeds(f"bitcoin-cli-regtest getmempoolentry {opened['funding_txo']['txid']}", timeout=60)
        mine(6)
        server.wait_until_succeeds("ldk-payer list-channels | grep -q '\"is_usable\": true'", timeout=120)
        invoice = call("ldk-client", "bolt11-receive-via-jit-channel 20000000msat")["invoice"]
        assert outcome(call("ldk-payer", f"bolt11-send {invoice}")["payment_id"]) == "SUCCEEDED"
        [channel] = channels("ldk-client")
        assert channel["channel_value_sats"] == 39600, channel
        assert channel["outbound_capacity_msat"] == 19800000, channel
        mine(6)

    with subtest("on the previous build, the LSP splices its own coins into the client's channel"):
        synced(lsp)
        client_id = call("ldk-client", "get-node-info")["node_id"]
        [jit] = [c for c in channels(lsp) if c["counterparty_node_id"] == client_id]
        server.succeed(f"{lsp} splice-in {jit['user_channel_id']} {client_id} 59400sat")
        server.wait_until_succeeds("bitcoin-cli-regtest getrawmempool | grep -qE '[0-9a-f]{64}'", timeout=60)
        mine(6)
        retry(lambda _: channels("ldk-client")[0]["channel_value_sats"] > 39600 + 59400, timeout_seconds=120)
        mine(6)
        synced(lsp)
        pre_header = header_versions()
        assert pre_header == (1, 1), pre_header
        server.succeed(f"test ! -e {wal} && test ! -e {shm}")
        print(f"pre_upgrade_header: {pre_header}")
        before = state()
        assert len(before["channels"]) == 2, before
        print(f"before: {before}")

    with subtest("on the package, the same state directory switches to WAL and keeps the channels and balances"):
        server.succeed("/run/booted-system/bin/switch-to-configuration test")
        server.wait_for_unit(f"{unit}.service")
        pid, exe = daemon()
        assert pid != old_pid and exe == "${package}/bin/ldk-server", (old_pid, pid, exe)
        server.succeed(f"journalctl -u {unit} _PID={pid} -o cat | grep -F 'Starting ldk-server version 0.1.0 (${package.src.rev})'")
        post_header = header_versions()
        assert post_header == (2, 2), post_header
        assert server.succeed(f"stat -c '%a %U' {marker}").split() == ["600", unit]
        assert server.succeed(f"cat {marker}") == "flavour=fork\ngeneration=6\n"
        server.succeed(f"test -f {wal} && test -f {shm}")
        print(f"post_upgrade_header: {post_header}")
        assert call(lsp, "get-node-info")["node_id"] == lsp_id
        retry(lambda _: all(c["is_usable"] for c in channels(lsp)), timeout_seconds=120)
        synced(lsp)
        after = state()
        print(f"after: {after}")
        assert after == before, (before, after)

    with subtest("on the package, a payment still routes to the client"):
        retry(lambda _: [c["is_usable"] for c in channels("ldk-client")] == [True], timeout_seconds=120)
        retry(lambda _: [c["is_usable"] for c in channels("ldk-payer")] == [True], timeout_seconds=120)
        pay_client(1000000, "upgrade")
        retry(lambda _: [c["outbound_capacity_msat"] for c in channels("ldk-client")] == [20800000], timeout_seconds=60)

    with subtest("crossing 100 monitor updates succeeds without lazy-removal errors"):
        jit_ch6 = jit["channel_id"][:6]
        client_p6 = client_id[:6]
        [payer_ch] = [c for c in channels(lsp) if c["counterparty_node_id"] != client_id]
        payer_ch6 = payer_ch["channel_id"][:6]
        payer_p6 = payer_ch["counterparty_node_id"][:6]
        routed = 0
        client_uid = max_update_id(jit_ch6, client_p6)
        payer_uid = max_update_id(payer_ch6, payer_p6)
        while client_uid < 104 or payer_uid < 104:
            assert routed < 60, (routed, client_uid, payer_uid)
            pay_client(10000, f"batch-{routed}")
            routed += 1
            client_uid = max_update_id(jit_ch6, client_p6)
            payer_uid = max_update_id(payer_ch6, payer_p6)
        expected_client_outbound = 20800000 + routed * 10000
        retry(lambda _: [c["outbound_capacity_msat"] for c in channels("ldk-client")] == [expected_client_outbound], timeout_seconds=60)
        assert client_uid > 100 and payer_uid > 100, (client_uid, payer_uid)
        print(f"updates_routed: {routed}, client_uid: {client_uid}, payer_uid: {payer_uid}")
        server.succeed(
            f"! journalctl -u {unit} _PID={pid} -o cat | grep -qE 'Gave up on|lazy removals panicked|Failed to clean up channel monitor updates'"
        )

    with subtest("abrupt power-off preserves the last settled WAL commit"):
        pay_client(10000, "pre-crash")
        expected_client_outbound += 10000
        retry(lambda _: [c["outbound_capacity_msat"] for c in channels("ldk-client")] == [expected_client_outbound], timeout_seconds=60)
        before_crash = state()
        before_crash_client_outbound = channels("ldk-client")[0]["outbound_capacity_msat"]
        crash_pid, _ = daemon()
        # Flush bitcoind's chainstate and keep tender-lsp-3 rollback-journal peers clean while the LSP stays live on WAL.
        server.succeed("systemctl stop ldk-client ldk-payer bitcoind-regtest")
        assert daemon() == (crash_pid, "${package}/bin/ldk-server"), daemon()
        wal_size = int(server.succeed(f"stat -c %s {wal}").strip())
        assert wal_size > 0, wal_size
        print(f"wal_bytes_before_crash: {wal_size}")
        server.crash()
        server.start()
        server.wait_for_unit("bitcoind-regtest.service")
        server.wait_for_file("/run/bitcoind-regtest/cookie")
        server.wait_for_unit(f"{unit}.service")
        _, exe = daemon()
        assert exe == "${package}/bin/ldk-server", exe
        assert call(lsp, "get-node-info")["node_id"] == lsp_id
        start_peer("client", client_liquidity, node=client_node)
        start_peer("payer", "")
        retry(lambda _: all(c["is_usable"] for c in channels(lsp)), timeout_seconds=120)
        retry(lambda _: [c["is_usable"] for c in channels("ldk-client")] == [True], timeout_seconds=120)
        retry(lambda _: [c["is_usable"] for c in channels("ldk-payer")] == [True], timeout_seconds=120)
        synced(lsp)
        after_crash = state()
        after_crash_client_outbound = channels("ldk-client")[0]["outbound_capacity_msat"]
        assert after_crash == before_crash, (before_crash, after_crash)
        assert after_crash_client_outbound == before_crash_client_outbound, (before_crash_client_outbound, after_crash_client_outbound)
        print(f"post_crash_client_outbound: {after_crash_client_outbound}")
        pay_client(10000, "post-crash")
        expected_client_outbound = after_crash_client_outbound + 10000
        retry(lambda _: [c["outbound_capacity_msat"] for c in channels("ldk-client")] == [expected_client_outbound], timeout_seconds=60)
        print(f"post_crash_payment_client_outbound: {expected_client_outbound}")

    with subtest("clean stop checkpoints WAL, removes sidecars, and leaves pruned monitor updates"):
        server.succeed(f"systemctl stop {unit}")
        server.succeed(f"test ! -e {wal} && test ! -e {shm}")
        stop_header = header_versions()
        assert stop_header == (2, 2), stop_header
        integrity = server.succeed(f"sqlite3 -readonly 'file:{db}?immutable=1' 'PRAGMA integrity_check;'").strip()
        assert integrity == "ok", integrity
        rows = server.succeed(
            f"sqlite3 -readonly 'file:{db}?immutable=1' \"SELECT secondary_namespace, key FROM ldk_node_data WHERE primary_namespace = 'monitor_updates';\""
        ).strip()
        assert rows, "expected remaining monitor_updates rows"
        by_monitor = {}
        for line in rows.splitlines():
            monitor, key = line.split("|", 1)
            by_monitor.setdefault(monitor, []).append(int(key))
        assert len(by_monitor) == 2, by_monitor
        for monitor, keys in sorted(by_monitor.items()):
            print(f"monitor_updates {monitor}: count={len(keys)} min={min(keys)} max={max(keys)}")
            assert min(keys) > 100, (monitor, min(keys), max(keys))

    with subtest("runtime state guard blocks downgrades, flavour switches, pre-marker WAL/utxo-split, and corrupt markers"):
        def journal_cursor():
            c = server.succeed(
                f"journalctl -u {unit} -n 0 --show-cursor | sed -n 's/^-- cursor: //p'"
            ).strip()
            assert c, "empty journal cursor"
            return c

        def journal_since(c):
            server.succeed("journalctl --sync")
            return server.succeed(f"journalctl -u {unit} --after-cursor='{c}' -o cat")

        def reset_unit():
            server.succeed(f"systemctl stop {unit} && systemctl reset-failed {unit}")

        cur = journal_cursor()
        rc, _ = server.execute("/run/booted-system/specialisation/previous/bin/switch-to-configuration test")
        assert rc in (0, 4), rc
        reset_unit()
        server.fail(f"systemctl start {unit}")
        log = journal_since(cur)
        print(f"--- guard refusal: fork downgrade (6 -> 3) ---\n{log}")
        assert "Starting ldk-server version 0." not in log, log
        assert "downgrade blocked" in log, log
        assert "state generation=6" in log and "state generation=3" in log, log
        assert state_dir in log and "specs/ldk-server-fork.md" in log, log
        assert "DO NOT delete" in log and "nixos-rebuild switch" in log, log
        assert server.succeed(f"cat {marker}") == "flavour=fork\ngeneration=6\n"

        reset_unit()
        cur = journal_cursor()
        rc, _ = server.execute("/run/booted-system/specialisation/upstream/bin/switch-to-configuration test")
        assert rc in (0, 4), rc
        reset_unit()
        server.fail(f"systemctl start {unit}")
        log = journal_since(cur)
        print(f"--- guard refusal: fork -> upstream (marker present) ---\n{log}")
        assert "Starting ldk-server version 0." not in log, log
        assert "belongs to flavour=fork (state generation=6)" in log, log
        assert "configured package is flavour=upstream (state generation=0)" in log, log
        assert "lsps2.enable = true" in log and 'profile = "full-lsp"' in log, log
        assert "DO NOT delete" in log, log
        assert server.succeed(f"cat {marker}") == "flavour=fork\ngeneration=6\n"

        reset_unit()
        server.succeed(f"rm -f {marker}")
        for utxo_artifact in [
            f"{state_dir}/regtest/macaroons/roots/utxo-split.toml",
            f"{state_dir}/regtest/macaroons/utxo-split.macaroon",
            f"{state_dir}/regtest/macaroons/.utxo-split-revoked",
        ]:
            server.succeed(f"runuser -u {unit} -- touch {utxo_artifact}")
            cur = journal_cursor()
            server.fail(f"systemctl start {unit}")
            log = journal_since(cur)
            print(f"--- guard refusal: pre-marker WAL + {utxo_artifact.rsplit('/', 1)[-1]} -> upstream ---\n{log}")
            assert "Starting ldk-server version 0." not in log, log
            assert "no state-guard marker" in log, log
            assert utxo_artifact in log and "SQLite WAL header 02 02" in log, log
            assert "at least state generation 6" in log, log
            server.succeed(f"test ! -e {marker}")
            server.succeed(f"rm -f {utxo_artifact}")
            reset_unit()

        cur = journal_cursor()
        server.fail(f"systemctl start {unit}")
        log = journal_since(cur)
        print(f"--- guard refusal: pre-marker WAL -> upstream ---\n{log}")
        assert "Starting ldk-server version 0." not in log, log
        assert "SQLite WAL header 02 02" in log and "at least state generation 4" in log, log
        assert "newest fork build that has ever run here" in log, log
        server.succeed(f"test ! -e {marker}")

        for bad_dir in [
            f"{state_dir}/regtest",
            f"{state_dir}/regtest/macaroons",
            f"{state_dir}/regtest/macaroons/roots",
        ]:
            reset_unit()
            server.succeed(f"chmod 000 {bad_dir}")
            try:
                cur = journal_cursor()
                server.fail(f"systemctl start {unit}")
                log = journal_since(cur)
                if bad_dir == f"{state_dir}/regtest":
                    print(f"--- guard refusal: non-traversable net_dir ---\n{log}")
                assert "Starting ldk-server version 0." not in log, log
                assert f"{bad_dir} exists without a state-guard marker and is not a readable, searchable directory" in log, log
                assert "revoked commitments" in log, log
                server.succeed(f"test ! -e {marker}")
            finally:
                server.succeed(f"chmod 700 {bad_dir}")
                reset_unit()

        server.succeed(f"chmod 000 {db}")
        try:
            cur = journal_cursor()
            server.fail(f"systemctl start {unit}")
            log = journal_since(cur)
            assert "Starting ldk-server version 0." not in log, log
            assert f"database path {db} exists without a state-guard marker and is not a readable regular file" in log, log
            assert "revoked commitments" in log, log
            server.succeed(f"test ! -e {marker}")
        finally:
            server.succeed(f"chmod 600 {db}")
            reset_unit()

        server.succeed(f"mv {db} {db}.real && ln -s {db}.real {db}")
        try:
            cur = journal_cursor()
            server.fail(f"systemctl start {unit}")
            log = journal_since(cur)
            assert "Starting ldk-server version 0." not in log, log
            assert f"database path {db} exists without a state-guard marker and is not a readable regular file" in log, log
            server.succeed(f"test ! -e {marker}")
        finally:
            server.succeed(f"rm -f {db} && mv {db}.real {db}")
            reset_unit()

        cur = journal_cursor()
        rc, _ = server.execute("/run/booted-system/specialisation/previous/bin/switch-to-configuration test")
        assert rc in (0, 4), rc
        reset_unit()
        server.fail(f"systemctl start {unit}")
        log = journal_since(cur)
        print(f"--- guard refusal: pre-marker WAL -> fork gen 3 ---\n{log}")
        assert "Starting ldk-server version 0." not in log, log
        assert "no state-guard marker" in log and "requires state generation >= 4" in log, log
        assert "state generation=3" in log, log
        assert "newest fork build that has ever run here" in log, log
        server.succeed(f"test ! -e {marker}")

        reset_unit()
        server.succeed(f"ln -s /etc/hostname {marker}")
        cur = journal_cursor()
        rc, _ = server.execute("/run/booted-system/bin/switch-to-configuration test")
        assert rc in (0, 4), rc
        reset_unit()
        server.fail(f"systemctl start {unit}")
        log = journal_since(cur)
        print(f"--- guard refusal: symlinked marker ---\n{log}")
        assert "Starting ldk-server version 0." not in log, log
        assert "is a symlink, not a regular file" in log, log
        assert "mv /var/lib/ldk-server-regtest/.tender-stack-state-guard" in log, log
        assert "DO NOT move or remove the marker before step 2" in log, log

        reset_unit()
        server.succeed(f"rm -f {marker}")
        server.succeed(f"runuser -u {unit} -- sh -c 'printf \"flavour=fork\\ngeneration=abc\\n\" > {marker}'")
        cur = journal_cursor()
        server.fail(f"systemctl start {unit}")
        log = journal_since(cur)
        print(f"--- guard refusal: malformed marker ---\n{log}")
        assert "Starting ldk-server version 0." not in log, log
        assert "invalid generation value 'abc'" in log, log

        reset_unit()
        server.succeed(f"rm -f {marker} && mkdir {marker} && chown {unit}:{unit} {marker}")
        cur = journal_cursor()
        server.fail(f"systemctl start {unit}")
        log = journal_since(cur)
        assert "Starting ldk-server version 0." not in log, log
        assert "is not a regular file" in log, log

        reset_unit()
        server.succeed(f"rmdir {marker} && runuser -u {unit} -- sh -c 'head -c 300 /dev/zero | tr \"\\0\" a > {marker}'")
        cur = journal_cursor()
        server.fail(f"systemctl start {unit}")
        log = journal_since(cur)
        assert "Starting ldk-server version 0." not in log, log
        assert "file exceeds 256 bytes" in log, log

        reset_unit()
        server.succeed(f"chmod 000 {marker}")
        cur = journal_cursor()
        server.fail(f"systemctl start {unit}")
        log = journal_since(cur)
        assert "Starting ldk-server version 0." not in log, log
        assert "is not readable" in log, log

        for bad_marker, expected_err in [
            ("flavour=fork\\ngeneration=0\\n", "fork marker has zero state generation"),
            ("flavour=upstream\\ngeneration=1\\n", "upstream marker has non-zero state generation 1"),
        ]:
            reset_unit()
            server.succeed(f"rm -f {marker}")
            server.succeed(f"runuser -u {unit} -- sh -c 'printf \"{bad_marker}\" > {marker}'")
            cur = journal_cursor()
            server.fail(f"systemctl start {unit}")
            log = journal_since(cur)
            assert "Starting ldk-server version 0." not in log, log
            assert expected_err in log, log

        reset_unit()
        server.succeed(f"rm -f {marker}")
        server.succeed(f"runuser -u {unit} -- sh -c 'printf \"flavour=upstream\\ngeneration=0\\n\" > {marker}'")
        cur = journal_cursor()
        server.fail(f"systemctl start {unit}")
        log = journal_since(cur)
        print(f"--- guard refusal: upstream -> fork (marker present) ---\n{log}")
        assert "Starting ldk-server version 0." not in log, log
        assert "belongs to flavour=upstream (state generation=0)" in log, log
        assert "configured package is flavour=fork (state generation=6)" in log, log
        expected_fresh_flow = (
            'To start a fresh fork node: first do that restore so the node runs, '
            'then export the seed with ldk-server-export-seed-regtest, close all channels, '
            'confirm no pending closure balances remain, sweep on-chain funds, '
            'stop ldk-server-regtest.service, move /var/lib/ldk-server-regtest aside, '
            'set services.tender-stack.ldk-server.regtest.lsps2.enable = true '
            '(or profile = "full-lsp" in tender-stack.toml), and run nixos-rebuild switch.'
        )
        assert expected_fresh_flow in log, log

        reset_unit()
        server.succeed(f"rm -f {marker}")
        server.succeed(f"systemctl start {unit}")
        server.wait_for_unit(f"{unit}.service")
        assert server.succeed(f"stat -c '%a %U' {marker}").split() == ["600", unit]
        assert server.succeed(f"cat {marker}") == "flavour=fork\ngeneration=6\n"
        assert call(lsp, "get-node-info")["node_id"] == lsp_id
        server.succeed(f"systemd-analyze security --no-pager --threshold=11 {unit}.service")
  '';
}
