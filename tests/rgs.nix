# Spec: specs/architecture.md: RGS on regtest, taking public channel gossip from CLN nodes, writing dual unpruned and pruned v2 snapshots, and exercising freshness grace, delta re-entry, toggle-off cleanup, pairing, and Prometheus metrics.
{ module, statusModule }:
let
  # Test-only node secrets; ids from `lightning-hsmtool getnodeid`.
  nodes = {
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
    charlie = {
      byte = "03";
      id = "03f52c5bef5885ffdf5f5b8ba7d2d612d79bff0ce6bbfc909288f8cf1afa600be5";
      port = 19848;
    };
  };
in
{
  name = "rgs";

  nodes.server =
    {
      config,
      lib,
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
      imports = [
        module
        statusModule
      ];
      services.tender-stack = {
        status.enable = true;
        rgs.regtest = {
          enable = true;
          peers = [ "${nodes.alice.id}@127.0.0.1:${toString nodes.alice.port}" ];
          backup = {
            enable = true;
            directory = "/var/backups/rgs-regtest-postgresql";
          };
        };
      };
      specialisation = {
        noHttp.configuration.services.tender-stack.rgs.regtest.http.enable = false;
        prunedCap.configuration.services.tender-stack.rgs.regtest.pruning = {
          enable = true;
          maxChannels = 1;
          maxNodes = 2;
        };
        prunedPinned.configuration.services.tender-stack.rgs.regtest.pruning = {
          enable = true;
          maxChannels = 1;
          maxNodes = 2;
          pinnedNodes = [ nodes.bob.id ];
        };
        pruningDisabled.configuration.services.tender-stack.rgs.regtest.pruning = {
          enable = false;
          maxChannels = 1;
          maxNodes = 2;
          pinnedNodes = [ nodes.bob.id ];
        };
        prunedHourly.configuration.services.tender-stack.rgs.regtest = {
          snapshotInterval = 3600;
          pruning = {
            enable = true;
            maxChannels = 1;
            maxNodes = 2;
            pinnedNodes = [ nodes.bob.id ];
          };
        };
      };
      virtualisation = {
        memorySize = 2048;
        # noHttp switches boundSymlinksToScope off, holding ~88k inodes during swap at 3,600 s granularity.
        diskSize = 4096;
      };
      systemd.services = {
        # A tenth of journald's default: one unfiltered generation would be suppressed.
        rgs-regtest.serviceConfig = {
          LogRateLimitIntervalSec = "30s";
          LogRateLimitBurst = 1000;
        };
      }
      // lib.mapAttrs' (
        name: node:
        lib.nameValuePair "cln-${name}" {
          wantedBy = [ "multi-user.target" ];
          wants = [ "bitcoind-regtest.service" ];
          after = [ "bitcoind-regtest.service" ];
          # The legacy 32-byte secret format, for a fixed node id.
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
      ) nodes;

      environment.systemPackages = [
        bitcoind.package
        pkgs.clightning
        pkgs.curl
        pkgs.xxd
      ]
      ++ config.systemd.services.rgs-regtest-postgresql.path;
    };

  testScript = ''
    import json
    import shlex
    import time

    def cli(node, command):
        return json.loads(server.succeed(f"lightning-cli --network=regtest --lightning-dir=/var/lib/cln-{node} {command}"))

    btc = "runuser -u bitcoind-regtest -- bitcoin-cli -regtest -rpccookiefile=/run/bitcoind-regtest/cookie"

    def mine(n, address):
        server.succeed(f"{btc} generatetoaddress {n} {address}")

    server.wait_for_unit("cln-alice.service")
    server.wait_for_unit("cln-bob.service")
    server.wait_for_unit("cln-charlie.service")
    server.wait_until_succeeds("lightning-cli --network=regtest --lightning-dir=/var/lib/cln-alice getinfo")
    server.wait_until_succeeds("lightning-cli --network=regtest --lightning-dir=/var/lib/cln-bob getinfo")
    server.wait_until_succeeds("lightning-cli --network=regtest --lightning-dir=/var/lib/cln-charlie getinfo")
    assert cli("alice", "getinfo")["id"] == "${nodes.alice.id}"
    assert cli("charlie", "getinfo")["id"] == "${nodes.charlie.id}"
    base_system = server.succeed("readlink -f /run/current-system").strip()

    alice_address = cli("alice", "newaddr bech32")["bech32"]
    mine(101, alice_address)
    server.wait_until_succeeds(
        "lightning-cli --network=regtest --lightning-dir=/var/lib/cln-alice getinfo | grep -q '\"blockheight\": 101'"
    )
    cli("alice", "connect ${nodes.bob.id}@127.0.0.1:${toString nodes.bob.port}")
    cli("alice", "-k fundchannel id=${nodes.bob.id} amount=1000000 announce=true")
    mine(6, alice_address)

    # RGS starts once it has a peer, and snapshots once it has a channel and both its updates.
    server.wait_until_succeeds("journalctl -u rgs-regtest | grep -q 'caught up with gossip!'", timeout=600)
    # Default 10,800 s interval with 3,600 s granularity, v1 off, and bounded symlinks emits 770 v2 links.
    server.wait_until_succeeds("test -e /var/lib/rgs-regtest/symlinks/v2/0.bin", timeout=900)
    server.wait_until_succeeds("journalctl -u rgs-regtest | grep -q 'Sleeping until next snapshot capture'", timeout=60)
    server.succeed("journalctl --sync")
    # Without LogFilterPatterns, each generation logs one line per symlink step and per link.
    rgs_log = server.succeed("journalctl -u rgs-regtest -o cat")
    assert "Snapshot interval: 10800 seconds (symlink granularity: 3600 seconds, enable_v1: false, bound_symlinks_to_scope: true)" in rgs_log, rgs_log
    assert "Symlinking: " not in rgs_log and "referenced scope" not in rgs_log, rgs_log
    server.succeed("journalctl -u rgs-regtest | grep -q 'Symlinking dummy: '")
    server.succeed(
        "journalctl -u rgs-regtest | grep -q "
        "'Persisting 18446744073709551615-second snapshot: .* (3 messages, 1 announcements, 2 updates'"
    )

    psql = "runuser -u rgs-regtest-postgresql -- psql --host=/run/rgs-regtest-postgresql --dbname=rgs-regtest --tuples-only --no-align"
    assert server.succeed(f"{psql} --command='SELECT count(*) FROM channel_announcements'").strip() == "1"
    assert server.succeed(f"{psql} --command=\"SELECT to_regclass('rgs_pruning_meta')\"").strip() == ""
    unpruned_stats = json.loads(server.succeed("cat /var/lib/rgs-regtest/symlinks/snapshot_stats.json"))
    assert (
        unpruned_stats["pruning_enabled"] is False
        and unpruned_stats["drain_active"] is False
        and unpruned_stats["dual_endpoints"] is False
        and unpruned_stats["candidate_channels"] == 1
        and unpruned_stats["kept_channels"] == 1
        and unpruned_stats["max_channels"] is None
        and unpruned_stats["candidate_nodes"] == 2
        and unpruned_stats["kept_nodes"] == 2
        and unpruned_stats["max_nodes"] is None
    ), unpruned_stats
    code = server.succeed("curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:18011/snapshot_stats.json")
    assert code == "404", code

    query = "--tuples-only --no-align --command='SELECT current_user, current_database()'"
    assert (
        server.succeed(f"HOME=/tmp/evil PGUSER=bogus PGDATABASE=bogus psql-rgs-regtest {query}").strip()
        == "rgs-regtest|rgs-regtest"
    )
    assert (
        server.succeed(
            "psql-rgs-regtest --tuples-only --no-align --command='SELECT count(*) FROM channel_announcements'"
        ).strip()
        == "1"
    )
    assert (
        server.succeed(
            "runuser -u rgs-regtest -- psql-rgs-regtest --tuples-only --no-align --command='SELECT count(*) FROM channel_announcements'"
        ).strip()
        == "1"
    )
    status, out = server.execute(f"runuser -u nobody -- psql-rgs-regtest {query} 2>&1")
    assert status == 2 and 'role "nobody" does not exist' in out, (status, out)

    server.succeed("systemctl start rgs-regtest-postgresql-backup-check.service")
    backup_info = json.loads(
        server.succeed("PGBACKREST_REPO1_PATH=/tmp/evil pgbackrest-rgs-regtest-postgresql info --output=json")
    )[0]
    assert backup_info["name"] == "rgs-regtest-postgresql", backup_info
    assert backup_info["status"]["code"] == 0, backup_info
    assert any(b["type"] == "full" for b in backup_info["backup"]), backup_info
    server.succeed("PGBACKREST_REPO1_PATH=/tmp/evil pgbackrest-rgs-regtest-postgresql check")
    cluster_info = json.loads(
        server.succeed("runuser -u rgs-regtest-postgresql -- pgbackrest-rgs-regtest-postgresql info --output=json")
    )[0]
    assert cluster_info["status"]["code"] == 0, cluster_info
    nobody_info = json.loads(
        server.succeed("runuser -u nobody -- pgbackrest-rgs-regtest-postgresql info --output=json")
    )[0]
    assert nobody_info["status"]["code"] == 99 and "Permission denied" in nobody_info["repo"][0]["status"]["message"], nobody_info
    status, out = server.execute("runuser -u nobody -- pgbackrest-rgs-regtest-postgresql check 2>&1")
    assert status == 27 and 'role "nobody" does not exist' in out, (status, out)

    # A v2 full snapshot: prefix, version, regtest's chain hash, then its reference timestamp.
    full = "/var/lib/rgs-regtest/symlinks/v2/0.bin"
    header = server.succeed(f"head -c 40 {full} | xxd -p -c 40").strip()
    assert header[:8] == "4c444b02", header
    assert header[8:72] == "06226e46111a0b59caaf126043eb5bbf28c34f3a5e332a1fc7b2b73cf188910f", header
    reference = int(header[72:80], 16)
    # The reference timestamp exists for v2, while v1 root links are suppressed by default.
    server.succeed(f"test -s /var/lib/rgs-regtest/symlinks/v2/{reference}.bin")
    server.succeed(f"test ! -e /var/lib/rgs-regtest/symlinks/{reference}.bin")
    server.succeed("test ! -e /var/lib/rgs-regtest/symlinks/0.bin")
    v2_links = int(server.succeed("find /var/lib/rgs-regtest/symlinks/v2 -maxdepth 1 -name '*.bin' | wc -l").strip())
    assert v2_links == 770, v2_links

    # Served as ldk-node asks: `<server url>/<timestamp>`, with no suffix.
    http = "http://127.0.0.1:18011/snapshot/v2"
    server.wait_for_open_port(18011)
    server.succeed(f"curl -sSf {http}/0 | cmp - {full}")
    server.succeed(f"curl -sSf -o /dev/null {http}/{reference}")
    for fallback in ["1", "1700000000"]:
        server.succeed(f"curl -sSf {http}/{fallback} | cmp - {full}")
    for path in [
        "/snapshot/v2/12345678901",
        "/snapshot/v2/0.bin",
        "/snapshot/v2/pruned/0",
        "/snapshot/v2/pruned/1700000000",
        "/snapshot/v2/pruned/0.bin",
        "/snapshot/v2/pruned/",
        "/snapshot/v2/pruned/pruned/0",
        "/snapshot/0",
        "/",
    ]:
        code = server.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' http://127.0.0.1:18011{path}")
        assert code == "404", (path, code)
    server.wait_until_succeeds("journalctl -u rgs-regtest-http | grep -q '\"GET /snapshot/v2/0 HTTP/1.1\" 200'")
    base_pairing_text = server.succeed("tender-stack status --pairing")
    assert (
        f"RGS_URL={http}" in base_pairing_text
        and "RGS_PRUNED_URL=" not in base_pairing_text
        and "# Note: RGS_PRUNED_URL" not in base_pairing_text
    ), base_pairing_text
    base_pairing_json = json.loads(server.succeed("tender-stack status --pairing --json"))
    assert base_pairing_json["pairing"] == [
        {
            "network": "regtest",
            "esplora": None,
            "vss": None,
            "rgs": http,
            "rgs_pruned": None,
            "lsp_address": None,
            "lsp_node_id": None,
            "lsp_peer": None,
            "lsps2_token_required": False,
        }
    ], base_pairing_json
    listeners = server.succeed("ss -Hltn sport = 18011").split()
    assert listeners[3] == "127.0.0.1:18011" and len(listeners) == 5, listeners

    assert server.succeed("stat -c '%a %U' /var/lib/rgs-regtest").split() == ["750", "rgs-regtest"]
    # What the serving unit needs: the group alone reads a snapshot through its link.
    server.succeed(f"setpriv --reuid=nobody --regid=rgs-regtest --clear-groups head -c 4 {full} | grep -q LDK")

    listeners = server.succeed("nsenter -t \"$(systemctl show -P MainPID rgs-regtest-postgresql)\" -n ss -Hltn")
    assert listeners == "", f"PostgreSQL listens on TCP: {listeners!r}"

    for unit in ["rgs-regtest", "rgs-regtest-postgresql", "rgs-regtest-http"]:
        assert server.succeed(f"systemctl show -P LimitCORE {unit}").strip() == "0", unit
        pid = server.succeed(f"systemctl show -P MainPID {unit}").strip()
        for d in ["/run", "/dev/shm", "/dev/mqueue", "/dev/hugepages"]:
            if d == "/dev/hugepages" and server.execute(f"nsenter -t {pid} -m test -d {d}")[0] != 0:
                continue
            status, out = server.execute(f"nsenter -t {pid} -m touch {d}/probe 2>&1")
            assert status != 0 and "Read-only file system" in out, (unit, d, out)
        if unit in ("rgs-regtest-postgresql", "rgs-regtest-http"):
            for p in ["/run/nscd", "/run/systemd/resolve", "/run/dbus"]:
                assert server.succeed(f"nsenter -t {pid} -m stat -c %a {p}").strip() == "0", (unit, p)
                assert server.succeed(f"nsenter -t {pid} -m ls -A {p}").strip() == "", (unit, p)
    assert server.succeed("systemctl show -P LimitCORE rgs-regtest-freshness-check").strip() == "0"

    def fc_journal(cursor):
        server.succeed("journalctl --sync")
        return server.succeed(f"journalctl -u rgs-regtest-freshness-check --after-cursor='{cursor}' -o cat")

    server.succeed("test -s /var/lib/rgs-regtest/network_graph.bin")
    t1 = int(server.succeed("cat /var/lib/rgs-regtest/symlinks/update_time.txt").strip())
    pid_before = server.succeed("systemctl show -P MainPID rgs-regtest").strip()
    mtime_before = server.succeed("stat -c %Y /run/rgs-regtest").strip()
    restart_cursor = server.succeed("journalctl -u rgs-regtest -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
    server.succeed("systemctl restart rgs-regtest")
    server.wait_until_succeeds(f"new=$(systemctl show -P MainPID rgs-regtest); [ \"$new\" != 0 ] && [ \"$new\" != {pid_before} ]", timeout=60)
    assert server.succeed("stat -c %Y /run/rgs-regtest").strip() == mtime_before
    server.wait_until_succeeds(f"journalctl -u rgs-regtest --after-cursor='{restart_cursor}' | grep -q 'Sleeping until next snapshot capture'", timeout=600)
    new_pid = server.succeed("systemctl show -P MainPID rgs-regtest").strip()
    assert new_pid not in ("", "0", pid_before), (pid_before, new_pid)
    server.succeed("journalctl --sync")
    restart_log = server.succeed(f"journalctl -u rgs-regtest _PID={new_pid} --after-cursor='{restart_cursor}' -o cat")
    for msg in [
        "Initialized from cached network graph!",
        "Backfilling latest gossip from cached network graph",
        "caught up with gossip!",
        "Initial sync complete!",
        "Sleeping until next snapshot capture",
    ]:
        assert msg in restart_log, (msg, restart_log)
    t2 = int(server.succeed("cat /var/lib/rgs-regtest/symlinks/update_time.txt").strip())
    assert t2 > t1, (t1, t2)
    header = server.succeed(f"head -c 40 {full} | xxd -p -c 40").strip()
    assert header[:8] == "4c444b02", header
    assert header[8:72] == "06226e46111a0b59caaf126043eb5bbf28c34f3a5e332a1fc7b2b73cf188910f", header
    server.succeed(f"curl -sSf {http}/0 | cmp - {full}")

    server.succeed("systemctl start rgs-regtest-freshness-check.service")
    server.succeed("journalctl --sync")
    orig_ts = server.succeed("cat /var/lib/rgs-regtest/symlinks/update_time.txt").strip()
    fc_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
    assert fc_cursor != "", "empty freshness-check journal cursor"
    server.succeed("printf '%s' \"$(( $(date +%s) - 14401 ))\" > /var/lib/rgs-regtest/symlinks/update_time.txt")
    status, _ = server.execute("systemctl start rgs-regtest-freshness-check.service")
    assert status != 0, "freshness check accepted a stale timestamp"
    fc_log = fc_journal(fc_cursor)
    assert "snapshot stale" in fc_log and "maxAge=14400s" in fc_log, fc_log
    server.succeed(f"printf '%s' {orig_ts} > /var/lib/rgs-regtest/symlinks/update_time.txt")
    server.succeed("systemctl reset-failed rgs-regtest-freshness-check.service")
    server.succeed("systemctl start rgs-regtest-freshness-check.service")

    fc_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
    server.succeed("printf 'not-a-number' > /var/lib/rgs-regtest/symlinks/update_time.txt")
    t0 = time.monotonic()
    status, _ = server.execute("systemctl start rgs-regtest-freshness-check.service")
    elapsed = time.monotonic() - t0
    assert status != 0 and elapsed < 3.0, (status, elapsed)
    fc_log = fc_journal(fc_cursor)
    assert "malformed timestamp" in fc_log and "not-a-number" in fc_log, fc_log
    server.succeed(f"printf '%s' {orig_ts} > /var/lib/rgs-regtest/symlinks/update_time.txt")
    server.succeed("systemctl reset-failed rgs-regtest-freshness-check.service")

    fc_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
    server.succeed("mv /var/lib/rgs-regtest/symlinks/v2/0.bin /var/lib/rgs-regtest/symlinks/v2/0.bin.bak")
    t0 = time.monotonic()
    status, _ = server.execute("systemctl start rgs-regtest-freshness-check.service")
    elapsed = time.monotonic() - t0
    assert status != 0 and elapsed >= 11.5, (status, elapsed)
    fc_log = fc_journal(fc_cursor)
    assert "snapshot missing or unreadable" in fc_log, fc_log
    server.succeed("mv /var/lib/rgs-regtest/symlinks/v2/0.bin.bak /var/lib/rgs-regtest/symlinks/v2/0.bin")
    server.succeed("systemctl reset-failed rgs-regtest-freshness-check.service")

    orig_runtime_mtime = server.succeed("stat -c %Y /run/rgs-regtest").strip()
    server.succeed("mv /var/lib/rgs-regtest/symlinks/update_time.txt /var/lib/rgs-regtest/symlinks/update_time.txt.bak")

    fc_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
    server.succeed("systemctl start rgs-regtest-freshness-check.service")
    fc_log = fc_journal(fc_cursor)
    assert "within initial-sync grace" in fc_log, fc_log

    fc_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
    server.succeed("touch -d \"@$(($(date +%s) - 14401))\" /run/rgs-regtest")
    status, _ = server.execute("systemctl start rgs-regtest-freshness-check.service")
    assert status != 0, "freshness check accepted expired initial-sync grace"
    fc_log = fc_journal(fc_cursor)
    assert "no snapshot after" in fc_log and "grace 14400s" in fc_log, fc_log

    server.succeed("mv /var/lib/rgs-regtest/symlinks/update_time.txt.bak /var/lib/rgs-regtest/symlinks/update_time.txt")
    server.succeed(f"touch -d '@{orig_runtime_mtime}' /run/rgs-regtest")
    server.succeed("systemctl reset-failed rgs-regtest-freshness-check.service")
    server.succeed("systemctl start rgs-regtest-freshness-check.service")

    server.wait_for_unit("rgs-regtest-freshness-check.timer")
    assert "OnCalendar=*:0/30" in server.succeed("systemctl cat rgs-regtest-freshness-check.timer")
    next_elapse = server.succeed("systemctl show -P NextElapseUSecRealtime rgs-regtest-freshness-check.timer").strip()
    assert next_elapse not in ("", "n/a"), next_elapse

    # A PostgreSQL restart ends RGS's connection, and with it RGS, which systemd restarts.
    pid = server.succeed("systemctl show -P MainPID rgs-regtest").strip()
    runtime_mtime = server.succeed("stat -c %Y /run/rgs-regtest").strip()
    cursor = server.succeed("journalctl -u rgs-regtest -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
    server.succeed("systemctl restart rgs-regtest-postgresql")
    server.wait_until_succeeds(f"journalctl -u rgs-regtest --after-cursor='{cursor}' | grep -q 'connection error'", timeout=30)
    server.wait_until_succeeds(f"new=$(systemctl show -P MainPID rgs-regtest); [ \"$new\" != 0 ] && [ \"$new\" != {pid} ]", timeout=60)
    assert server.succeed("stat -c %Y /run/rgs-regtest").strip() == runtime_mtime

    server.succeed("systemctl stop rgs-regtest.service")
    server.succeed("test ! -e /run/rgs-regtest")
    req_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
    status, out = server.execute("systemctl start rgs-regtest-freshness-check.service 2>&1")
    assert status != 0 and "dependency job" in out, (status, out)
    req_log = fc_journal(req_cursor)
    assert "failed with result 'dependency'" in req_log, req_log
    assert server.succeed("systemctl is-active rgs-regtest.service || true").strip() == "inactive"
    next_elapse = server.succeed("systemctl show -P NextElapseUSecRealtime rgs-regtest-freshness-check.timer").strip()
    assert next_elapse not in ("", "n/a"), next_elapse

    server.succeed("journalctl --sync")
    timer_miss_cursor = server.succeed(
        "journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'"
    ).strip()
    assert timer_miss_cursor != "", "empty timer-miss journal cursor"
    last_trigger_before = server.succeed(
        "systemctl show -P LastTriggerUSec rgs-regtest-freshness-check.timer"
    ).strip()
    server.succeed(
        "install -d -m 0755 /run/systemd/system/rgs-regtest-freshness-check.timer.d && "
        "printf '[Timer]\\nOnCalendar=\\nOnCalendar=*:*:0/5\\nAccuracySec=1s\\n' "
        "> /run/systemd/system/rgs-regtest-freshness-check.timer.d/test-interval.conf && "
        "systemctl daemon-reload && systemctl restart rgs-regtest-freshness-check.timer"
    )
    timer_miss_log = ""
    for _ in range(60):
        cur_trigger = server.succeed(
            "systemctl show -P LastTriggerUSec rgs-regtest-freshness-check.timer"
        ).strip()
        if cur_trigger not in ("", "n/a", last_trigger_before):
            timer_miss_log = fc_journal(timer_miss_cursor)
            if "failed with result 'dependency'" in timer_miss_log:
                break
        time.sleep(0.5)
    assert "Dependency failed for" in timer_miss_log and "failed with result 'dependency'" in timer_miss_log, timer_miss_log
    assert server.succeed("systemctl is-active rgs-regtest.service || true").strip() == "inactive"
    assert server.succeed("systemctl show -P ActiveState rgs-regtest-freshness-check.timer").strip() == "active"
    assert server.succeed("systemctl show -P SubState rgs-regtest-freshness-check.timer").strip() == "waiting"
    next_elapse = server.succeed("systemctl show -P NextElapseUSecRealtime rgs-regtest-freshness-check.timer").strip()
    assert next_elapse not in ("", "n/a"), next_elapse

    server.succeed("systemctl start rgs-regtest.service")
    server.wait_for_unit("rgs-regtest.service")
    assert server.succeed("stat -c '%a %U' /run/rgs-regtest").split() == ["750", "rgs-regtest"]
    pre_switch_pid = server.succeed("systemctl show -P MainPID rgs-regtest").strip()
    server.wait_until_succeeds(
        f"journalctl -u rgs-regtest _PID={pre_switch_pid} | grep -q 'Sleeping until next snapshot capture'",
        timeout=600,
    )

    server.succeed("journalctl --sync")
    timer_ok_cursor = server.succeed(
        "journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'"
    ).strip()
    last_trigger_ok = server.succeed(
        "systemctl show -P LastTriggerUSec rgs-regtest-freshness-check.timer"
    ).strip()
    timer_ok_log = ""
    for _ in range(60):
        cur_trigger = server.succeed(
            "systemctl show -P LastTriggerUSec rgs-regtest-freshness-check.timer"
        ).strip()
        if cur_trigger not in ("", "n/a", last_trigger_ok):
            timer_ok_log = fc_journal(timer_ok_cursor)
            if "Finished Check that rgs-regtest's snapshots are fresh." in timer_ok_log:
                break
        time.sleep(0.5)
    assert "Finished Check that rgs-regtest's snapshots are fresh." in timer_ok_log, timer_ok_log
    assert server.succeed("systemctl show -P Result rgs-regtest-freshness-check.service").strip() == "success"
    assert server.succeed("systemctl show -P ExecMainStatus rgs-regtest-freshness-check.service").strip() == "0"
    server.succeed(
        "rm -f /run/systemd/system/rgs-regtest-freshness-check.timer.d/test-interval.conf && "
        "rmdir /run/systemd/system/rgs-regtest-freshness-check.timer.d && "
        "systemctl daemon-reload && systemctl restart rgs-regtest-freshness-check.timer"
    )

    server.succeed("systemd-analyze security --no-pager --threshold=11 rgs-regtest.service")
    server.succeed("systemd-analyze security --no-pager --threshold=5 rgs-regtest-postgresql.service")
    server.succeed("systemd-analyze security --no-pager --threshold=11 rgs-regtest-http.service")
    server.succeed("systemd-analyze security --no-pager --threshold=2 rgs-regtest-freshness-check.service")

    def prom_samples(text):
        out = {}
        for line in text.splitlines():
            if not line or line.startswith("#"):
                continue
            metric, value = line.rsplit(" ", 1)
            out[metric] = int(value)
        return out

    def switch_rgs(spec_name):
        server.succeed("journalctl --sync")
        pid_before = server.succeed("systemctl show -P MainPID rgs-regtest").strip()
        cur = server.succeed("journalctl -u rgs-regtest -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        server.succeed(f"{base_system}/specialisation/{spec_name}/bin/switch-to-configuration switch")
        server.wait_until_succeeds(
            f"new=$(systemctl show -P MainPID rgs-regtest); [ \"$new\" != 0 ] && [ \"$new\" != {pid_before} ]",
            timeout=60,
        )
        new_pid = server.succeed("systemctl show -P MainPID rgs-regtest").strip()
        server.wait_until_succeeds(
            f"journalctl -u rgs-regtest _PID={new_pid} --after-cursor='{cur}' | grep -q 'Sleeping until next snapshot capture'",
            timeout=600,
        )
        server.succeed("journalctl --sync")
        return server.succeed(f"journalctl -u rgs-regtest _PID={new_pid} --after-cursor='{cur}' -o cat")

    with subtest("dual-endpoint pruning enforces channel/node caps, freshness grace, pinnedNodes, delta re-entry, toggle-off cleanup, pairing, and Prometheus"):
        base_prom = prom_samples(server.succeed("tender-stack status --prometheus"))
        assert base_prom['tender_stack_rgs_dual_endpoints{network="regtest"}'] == 0, base_prom

        cli("alice", "connect ${nodes.charlie.id}@127.0.0.1:${toString nodes.charlie.port}")
        cli("alice", "-k fundchannel id=${nodes.charlie.id} amount=2000000 announce=true")
        mine(6, alice_address)
        server.wait_until_succeeds(
            f"{psql} --command='SELECT count(*) FROM channel_announcements' | grep -qx 2",
            timeout=180,
        )
        server.wait_until_succeeds(
            f"{psql} --command='SELECT count(*) FROM (SELECT short_channel_id FROM channel_updates GROUP BY short_channel_id HAVING count(DISTINCT direction) = 2) t' | grep -qx 2",
            timeout=180,
        )
        bob_scid = server.succeed(
            f"{psql} --command='SELECT short_channel_id FROM channel_announcements WHERE funding_amount_sats = 1000000'"
        ).strip()
        charlie_scid = server.succeed(
            f"{psql} --command='SELECT short_channel_id FROM channel_announcements WHERE funding_amount_sats = 2000000'"
        ).strip()
        assert bob_scid and charlie_scid and bob_scid != charlie_scid, (bob_scid, charlie_scid)

        cap_log = switch_rgs("prunedCap")
        assert "Pruning evicted 1 of 2 candidate channels with zero pinned nodes configured" in cap_log, cap_log
        assert "Snapshot summary at " in cap_log, cap_log
        assert any(
            "Persisting 18446744073709551615-second pruned snapshot: " in line
            and "(3 messages, 1 announcements, 2 updates" in line
            for line in cap_log.splitlines()
        ), cap_log
        assert any(
            "Persisting 18446744073709551615-second snapshot: " in line
            and "(6 messages, 2 announcements, 4 updates" in line
            for line in cap_log.splitlines()
        ), cap_log
        kept_scids = server.succeed(f"{psql} --command='SELECT short_channel_id FROM rgs_pruned_channels'").split()
        assert kept_scids == [charlie_scid], (kept_scids, charlie_scid)

        pruned_full = "/var/lib/rgs-regtest/symlinks/v2/pruned/0.bin"
        pruned_header = server.succeed(f"head -c 40 {pruned_full} | xxd -p -c 40").strip()
        assert pruned_header[:8] == "4c444b02", pruned_header
        assert pruned_header[8:72] == "06226e46111a0b59caaf126043eb5bbf28c34f3a5e332a1fc7b2b73cf188910f", pruned_header
        pruned_ref = int(pruned_header[72:80], 16)
        server.succeed(f"curl -sSf {http}/0 | cmp - {full}")
        server.succeed(f"curl -sSf {http}/pruned/0 | cmp - {pruned_full}")
        server.succeed(f"curl -sSf {http}/pruned/1700000000 | cmp - {pruned_full}")
        server.succeed(f"curl -sSf -o /dev/null {http}/{pruned_ref}")
        server.succeed(f"curl -sSf -o /dev/null {http}/pruned/{pruned_ref}")
        full_size = int(server.succeed(f"stat -L -c %s {full}").strip())
        pruned_size = int(server.succeed(f"stat -L -c %s {pruned_full}").strip())
        assert pruned_size < full_size, (pruned_size, full_size)
        v2_cap_links = int(server.succeed("find /var/lib/rgs-regtest/symlinks/v2 -maxdepth 1 -name '*.bin' | wc -l").strip())
        pruned_cap_links = int(server.succeed("find /var/lib/rgs-regtest/symlinks/v2/pruned -maxdepth 1 -name '*.bin' | wc -l").strip())
        assert (v2_cap_links, pruned_cap_links) == (770, 770), (v2_cap_links, pruned_cap_links)
        for path in [
            "/snapshot/v2/12345678901",
            "/snapshot/v2/pruned/12345678901",
            "/snapshot/v2/pruned/0.bin",
            "/snapshot/v2/pruned/",
            "/snapshot/v2/pruned/pruned/0",
        ]:
            code = server.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' http://127.0.0.1:18011{path}")
            assert code == "404", (path, code)

        cap_stats = json.loads(server.succeed("cat /var/lib/rgs-regtest/symlinks/snapshot_stats.json"))
        assert (
            cap_stats["pruning_enabled"] is True
            and cap_stats["drain_active"] is False
            and cap_stats["dual_endpoints"] is True
            and cap_stats["candidate_channels"] == 2
            and cap_stats["kept_channels"] == 1
            and cap_stats["max_channels"] == 1
            and cap_stats["candidate_nodes"] == 3
            and cap_stats["kept_nodes"] == 2
            and cap_stats["max_nodes"] == 2
            and cap_stats["pinned_nodes_count"] == 0
            and cap_stats["pinned_channels"] == 0
        ), cap_stats

        cap_status = json.loads(server.succeed("tender-stack status --json --check"))
        assert cap_status["healthy"] is True, cap_status
        assert cap_status["services"]["rgs"]["regtest"]["snapshot_stats"]["dual_endpoints"] is True, cap_status
        assert cap_status["services"]["rgs"]["regtest"]["snapshot_stats"]["kept_channels"] == 1, cap_status
        cap_pairing_text = server.succeed("tender-stack status --pairing --check")
        assert (
            f"RGS_URL={http}" in cap_pairing_text
            and f"RGS_PRUNED_URL={http}/pruned" in cap_pairing_text
            and "# Note: RGS_PRUNED_URL is the bounded stream" in cap_pairing_text
        ), cap_pairing_text
        cap_pairing_json = json.loads(server.succeed("tender-stack status --pairing --json --check"))
        assert cap_pairing_json["pairing"][0]["rgs"] == http, cap_pairing_json
        assert cap_pairing_json["pairing"][0]["rgs_pruned"] == f"{http}/pruned", cap_pairing_json
        cap_prom = prom_samples(server.succeed("tender-stack status --prometheus"))
        assert cap_prom['tender_stack_rgs_dual_endpoints{network="regtest"}'] == 1, cap_prom
        assert cap_prom['tender_stack_rgs_channels_kept{network="regtest"}'] == 1, cap_prom
        assert cap_prom['tender_stack_rgs_channels_candidate{network="regtest"}'] == 2, cap_prom
        assert cap_prom['tender_stack_rgs_nodes_kept{network="regtest"}'] == 2, cap_prom
        assert cap_prom['tender_stack_rgs_nodes_candidate{network="regtest"}'] == 3, cap_prom
        assert cap_prom['tender_stack_rgs_pinned_nodes{network="regtest"}'] == 0, cap_prom
        assert cap_prom['tender_stack_rgs_pinned_channels{network="regtest"}'] == 0, cap_prom

        server.succeed("systemctl start rgs-regtest-freshness-check.service")
        stats_path = "/var/lib/rgs-regtest/symlinks/snapshot_stats.json"
        orig_cap_stats = server.succeed(f"cat {stats_path}")
        orig_cap_ts = server.succeed("cat /var/lib/rgs-regtest/symlinks/update_time.txt").strip()
        orig_cap_mtime = server.succeed("stat -c %Y /run/rgs-regtest").strip()

        server.succeed(f"mv {pruned_full} {pruned_full}.bak")
        fc_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        status, _ = server.execute("systemctl start rgs-regtest-freshness-check.service")
        assert status != 0, "freshness check granted grace after dual_endpoints: true"
        fc_log = fc_journal(fc_cursor)
        assert "snapshot missing or unreadable" in fc_log and "v2/pruned/0.bin" in fc_log, fc_log

        pre_dual_stats = json.dumps({**cap_stats, "dual_endpoints": False})
        server.succeed(f"printf '%s' {shlex.quote(pre_dual_stats)} > {stats_path}")
        server.succeed(f"ln -s /nonexistent-pruned-target {pruned_full}")
        server.succeed("systemctl reset-failed rgs-regtest-freshness-check.service")
        fc_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        status, _ = server.execute("systemctl start rgs-regtest-freshness-check.service")
        assert status != 0, "freshness check granted grace to a dangling v2/pruned/0.bin symlink"
        fc_log = fc_journal(fc_cursor)
        assert "snapshot missing or unreadable" in fc_log, fc_log
        server.succeed(f"rm -f {pruned_full}")

        server.succeed("systemctl reset-failed rgs-regtest-freshness-check.service")
        fc_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        server.succeed("systemctl start rgs-regtest-freshness-check.service")
        fc_log = fc_journal(fc_cursor)
        assert "within dual-endpoint initial-sync grace" in fc_log, fc_log

        server.succeed("touch -d \"@$(($(date +%s) - 14401))\" /run/rgs-regtest")
        fc_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        status, _ = server.execute("systemctl start rgs-regtest-freshness-check.service")
        assert status != 0, "freshness check accepted expired dual-endpoint grace"
        fc_log = fc_journal(fc_cursor)
        assert "no pruned snapshot after" in fc_log and "grace 14400s" in fc_log, fc_log
        server.succeed(f"touch -d '@{orig_cap_mtime}' /run/rgs-regtest")

        server.succeed("printf '%s' \"$(( $(date +%s) - 14401 ))\" > /var/lib/rgs-regtest/symlinks/update_time.txt")
        server.succeed("systemctl reset-failed rgs-regtest-freshness-check.service")
        fc_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        status, _ = server.execute("systemctl start rgs-regtest-freshness-check.service")
        assert status != 0, "freshness check masked stale update_time.txt during dual-endpoint grace"
        fc_log = fc_journal(fc_cursor)
        assert "snapshot stale" in fc_log and "v2/pruned/0.bin missing" in fc_log, fc_log

        server.succeed(f"printf '%s' {orig_cap_ts} > /var/lib/rgs-regtest/symlinks/update_time.txt")
        server.succeed(f"printf '%s' {shlex.quote(orig_cap_stats)} > {stats_path}")
        server.succeed(f"mv {pruned_full}.bak {pruned_full}")
        server.succeed("systemctl reset-failed rgs-regtest-freshness-check.service")
        server.succeed("systemctl start rgs-regtest-freshness-check.service")

        # Backdate DB seen past the 3-hour scope so 10800s delta inclusion requires forced re-entry.
        server.succeed(
            f"{psql} --command=\"UPDATE channel_announcements SET seen = seen - INTERVAL '12 hours'; "
            "UPDATE channel_updates SET seen = seen - INTERVAL '12 hours';\""
        )

        pinned_log = switch_rgs("prunedPinned")
        assert "Snapshot summary at " in pinned_log, pinned_log
        assert any(
            "Persisting 10800-second pruned snapshot:" in line and "(3 messages, 1 announcements, 2 updates" in line
            for line in pinned_log.splitlines()
        ), pinned_log
        assert any(
            "Persisting 18446744073709551615-second snapshot: " in line
            and "(6 messages, 2 announcements, 4 updates" in line
            for line in pinned_log.splitlines()
        ), pinned_log
        server.succeed(f"curl -sSf {http}/0 | cmp - {full}")
        server.succeed(f"curl -sSf {http}/pruned/0 | cmp - {pruned_full}")
        kept_scids = server.succeed(f"{psql} --command='SELECT short_channel_id FROM rgs_pruned_channels'").split()
        assert kept_scids == [bob_scid], (kept_scids, bob_scid)
        pinned_stats = json.loads(server.succeed("cat /var/lib/rgs-regtest/symlinks/snapshot_stats.json"))
        assert (
            pinned_stats["pruning_enabled"] is True
            and pinned_stats["drain_active"] is False
            and pinned_stats["dual_endpoints"] is True
            and pinned_stats["candidate_channels"] == 2
            and pinned_stats["kept_channels"] == 1
            and pinned_stats["pinned_nodes_count"] == 1
            and pinned_stats["pinned_channels"] == 1
            and pinned_stats["entered_channels"] == 1
            and pinned_stats["evicted_channels"] == 1
            and pinned_stats["entered_nodes"] == 1
            and pinned_stats["evicted_nodes"] == 1
            and pinned_stats["entered_channels_7d"] >= 1
            and pinned_stats["evicted_channels_7d"] >= 1
            and pinned_stats["entered_nodes_7d"] >= 1
            and pinned_stats["evicted_nodes_7d"] >= 1
        ), pinned_stats
        pinned_prom = prom_samples(server.succeed("tender-stack status --prometheus"))
        assert pinned_prom['tender_stack_rgs_dual_endpoints{network="regtest"}'] == 1, pinned_prom
        assert pinned_prom['tender_stack_rgs_pinned_nodes{network="regtest"}'] == 1, pinned_prom
        assert pinned_prom['tender_stack_rgs_pinned_channels{network="regtest"}'] == 1, pinned_prom
        assert pinned_prom['tender_stack_rgs_channels_entered_7d{network="regtest"}'] >= 1, pinned_prom
        assert pinned_prom['tender_stack_rgs_channels_evicted_7d{network="regtest"}'] >= 1, pinned_prom
        assert pinned_prom['tender_stack_rgs_nodes_entered_7d{network="regtest"}'] >= 1, pinned_prom
        assert pinned_prom['tender_stack_rgs_nodes_evicted_7d{network="regtest"}'] >= 1, pinned_prom

        disabled_log = switch_rgs("pruningDisabled")
        env_text = server.succeed("systemctl show -P Environment rgs-regtest")
        assert "RAPID_GOSSIP_SYNC_SERVER_PRUNE_" not in env_text, env_text
        assert any(
            "Persisting 18446744073709551615-second snapshot:" in line and "2 announcements, 4 updates" in line
            for line in disabled_log.splitlines()
        ), disabled_log
        assert server.succeed(f"{psql} --command='SELECT count(*) FROM rgs_pruning_meta'").strip() == "0"
        assert server.succeed(f"{psql} --command='SELECT count(*) FROM rgs_pruned_channels'").strip() == "0"
        server.succeed("test ! -e /var/lib/rgs-regtest/symlinks/v2/pruned")
        server.succeed(f"curl -sSf {http}/0 | cmp - {full}")
        code = server.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {http}/pruned/0")
        assert code == "404", code
        server.succeed("systemctl start rgs-regtest-freshness-check.service")
        disabled_stats = json.loads(server.succeed("cat /var/lib/rgs-regtest/symlinks/snapshot_stats.json"))
        assert (
            disabled_stats["pruning_enabled"] is False
            and disabled_stats["drain_active"] is False
            and disabled_stats["dual_endpoints"] is False
            and disabled_stats["candidate_channels"] == 2
            and disabled_stats["kept_channels"] == 2
            and disabled_stats["max_channels"] is None
            and disabled_stats["candidate_nodes"] == 3
            and disabled_stats["kept_nodes"] == 3
            and disabled_stats["max_nodes"] is None
            and disabled_stats["entered_channels"] == 0
            and disabled_stats["evicted_channels"] == 0
        ), disabled_stats
        disabled_status = json.loads(server.succeed("tender-stack status --json --check"))
        assert disabled_status["healthy"] is True, disabled_status
        assert disabled_status["services"]["rgs"]["regtest"]["snapshot_stats"]["drain_active"] is False, disabled_status
        assert disabled_status["services"]["rgs"]["regtest"]["snapshot_stats"]["dual_endpoints"] is False, disabled_status
        assert disabled_status["services"]["rgs"]["regtest"]["snapshot_stats"]["kept_channels"] == 2, disabled_status
        disabled_pairing_text = server.succeed("tender-stack status --pairing --check")
        assert (
            f"RGS_URL={http}" in disabled_pairing_text
            and "RGS_PRUNED_URL=" not in disabled_pairing_text
            and "# Note: RGS_PRUNED_URL" not in disabled_pairing_text
        ), disabled_pairing_text
        disabled_pairing_json = json.loads(server.succeed("tender-stack status --pairing --json --check"))
        assert disabled_pairing_json["pairing"][0]["rgs"] == http, disabled_pairing_json
        assert disabled_pairing_json["pairing"][0]["rgs_pruned"] is None, disabled_pairing_json
        disabled_prom = prom_samples(server.succeed("tender-stack status --prometheus"))
        assert disabled_prom['tender_stack_rgs_dual_endpoints{network="regtest"}'] == 0, disabled_prom

        unpriv_status = json.loads(server.succeed("runuser -u nobody -- tender-stack status --json"))
        assert "permission denied" in unpriv_status["services"]["rgs"]["regtest"]["snapshot_stats"]["error"], unpriv_status

    with subtest("hourly opt-in (3600 s) bounds symlinks to 514, enforces maxAge 7200, and keeps 14400 s grace floor"):
        hourly_log = switch_rgs("prunedHourly")
        assert "Snapshot interval: 3600 seconds (symlink granularity: 3600 seconds, enable_v1: false, bound_symlinks_to_scope: true)" in hourly_log, hourly_log
        hourly_env = server.succeed("systemctl show -P Environment rgs-regtest")
        assert "RAPID_GOSSIP_SYNC_SERVER_SNAPSHOT_INTERVAL=3600" in hourly_env, hourly_env
        assert "RAPID_GOSSIP_SYNC_SERVER_SYMLINK_GRANULARITY_INTERVAL=3600" in hourly_env, hourly_env
        assert "RAPID_GOSSIP_SYNC_SERVER_ENABLE_V1=false" in hourly_env, hourly_env
        assert "RAPID_GOSSIP_SYNC_SERVER_BOUND_SYMLINKS_TO_SCOPE=true" in hourly_env, hourly_env
        hourly_header = server.succeed(f"head -c 40 {full} | xxd -p -c 40").strip()
        hourly_ref = int(hourly_header[72:80], 16)
        assert hourly_ref % 3600 == 0, hourly_ref
        server.succeed(f"test ! -e /var/lib/rgs-regtest/symlinks/{hourly_ref}.bin")
        hourly_v2_links = int(server.succeed("find /var/lib/rgs-regtest/symlinks/v2 -maxdepth 1 -name '*.bin' | wc -l").strip())
        hourly_pruned_links = int(server.succeed("find /var/lib/rgs-regtest/symlinks/v2/pruned -maxdepth 1 -name '*.bin' | wc -l").strip())
        assert (hourly_v2_links, hourly_pruned_links) == (514, 514), (hourly_v2_links, hourly_pruned_links)
        server.succeed(f"curl -sSf {http}/0 | cmp - {full}")
        server.succeed(f"curl -sSf {http}/pruned/0 | cmp - {pruned_full}")
        server.succeed(f"curl -sSf -o /dev/null {http}/pruned/{hourly_ref}")

        secs_past_hour = int(server.succeed("date +%M:%S | awk -F: '{print $1*60+$2}'").strip())
        if secs_past_hour >= 3420 or secs_past_hour <= 30:
            sleep_secs = (3635 - secs_past_hour) % 3600
            server.succeed(f"sleep {sleep_secs}")

        stats_path = "/var/lib/rgs-regtest/symlinks/snapshot_stats.json"
        orig_h_stats = server.succeed(f"cat {stats_path}")
        h_stats_obj = json.loads(orig_h_stats)
        orig_h_ts = server.succeed("cat /var/lib/rgs-regtest/symlinks/update_time.txt").strip()
        orig_h_mtime = server.succeed("stat -c %Y /run/rgs-regtest").strip()

        server.succeed("printf '%s' \"$(( $(date +%s) - 7201 ))\" > /var/lib/rgs-regtest/symlinks/update_time.txt")
        fc_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        status, _ = server.execute("systemctl start rgs-regtest-freshness-check.service")
        assert status != 0, "hourly freshness check accepted a 7201s-old snapshot"
        fc_log = fc_journal(fc_cursor)
        assert "snapshot stale" in fc_log and "maxAge=7200s" in fc_log, fc_log

        server.succeed("mv /var/lib/rgs-regtest/symlinks/update_time.txt /var/lib/rgs-regtest/symlinks/update_time.txt.bak")
        server.succeed("touch -d \"@$(($(date +%s) - 10000))\" /run/rgs-regtest")
        server.succeed("systemctl reset-failed rgs-regtest-freshness-check.service")
        fc_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        server.succeed("systemctl start rgs-regtest-freshness-check.service")
        fc_log = fc_journal(fc_cursor)
        assert "within initial-sync grace" in fc_log and "14400s" in fc_log, fc_log

        server.succeed("touch -d \"@$(($(date +%s) - 14401))\" /run/rgs-regtest")
        fc_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        status, _ = server.execute("systemctl start rgs-regtest-freshness-check.service")
        assert status != 0, "hourly freshness check accepted expired 14401s initial-sync grace"
        fc_log = fc_journal(fc_cursor)
        assert "no snapshot after" in fc_log and "grace 14400s" in fc_log, fc_log
        server.succeed("mv /var/lib/rgs-regtest/symlinks/update_time.txt.bak /var/lib/rgs-regtest/symlinks/update_time.txt")

        server.succeed(f"mv {pruned_full} {pruned_full}.bak")
        pre_dual_h = json.dumps({**h_stats_obj, "dual_endpoints": False})
        server.succeed(f"printf '%s' {shlex.quote(pre_dual_h)} > {stats_path}")
        server.succeed("printf '%s' \"$(( $(date +%s) - 10000 ))\" > /var/lib/rgs-regtest/symlinks/update_time.txt")
        server.succeed("touch -d \"@$(($(date +%s) - 10000))\" /run/rgs-regtest")
        server.succeed("systemctl reset-failed rgs-regtest-freshness-check.service")
        fc_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        server.succeed("systemctl start rgs-regtest-freshness-check.service")
        fc_log = fc_journal(fc_cursor)
        assert "within dual-endpoint initial-sync grace" in fc_log and "14400s" in fc_log, fc_log

        server.succeed("touch -d \"@$(($(date +%s) - 14401))\" /run/rgs-regtest")
        fc_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        status, _ = server.execute("systemctl start rgs-regtest-freshness-check.service")
        assert status != 0, "hourly dual-endpoint transition accepted uptime 14401s"
        fc_log = fc_journal(fc_cursor)
        assert "no pruned snapshot after" in fc_log and "grace 14400s" in fc_log, fc_log

        server.succeed("touch -d \"@$(($(date +%s) - 10000))\" /run/rgs-regtest")
        server.succeed("printf '%s' \"$(( $(date +%s) - 14401 ))\" > /var/lib/rgs-regtest/symlinks/update_time.txt")
        server.succeed("systemctl reset-failed rgs-regtest-freshness-check.service")
        fc_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        status, _ = server.execute("systemctl start rgs-regtest-freshness-check.service")
        assert status != 0, "hourly dual-endpoint transition accepted age 14401s"
        fc_log = fc_journal(fc_cursor)
        assert "snapshot stale" in fc_log and "grace=14400s" in fc_log and "v2/pruned/0.bin missing" in fc_log, fc_log

        server.succeed(f"printf '%s' {shlex.quote(orig_h_stats)} > {stats_path}")
        server.succeed("printf '%s' \"$(( $(date +%s) - 10000 ))\" > /var/lib/rgs-regtest/symlinks/update_time.txt")
        server.succeed("systemctl reset-failed rgs-regtest-freshness-check.service")
        fc_cursor = server.succeed("journalctl -u rgs-regtest-freshness-check -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        status, _ = server.execute("systemctl start rgs-regtest-freshness-check.service")
        assert status != 0, "hourly post-transition check masked age 10000s when dual_endpoints is true"
        fc_log = fc_journal(fc_cursor)
        assert "snapshot stale" in fc_log and "maxAge=7200s" in fc_log and "v2/pruned/0.bin missing" in fc_log, fc_log

        server.succeed(f"printf '%s' {shlex.quote(orig_h_stats)} > {stats_path}")
        server.succeed(f"printf '%s' {orig_h_ts} > /var/lib/rgs-regtest/symlinks/update_time.txt")
        server.succeed(f"touch -d '@{orig_h_mtime}' /run/rgs-regtest")
        server.succeed(f"mv {pruned_full}.bak {pruned_full}")
        server.succeed("systemctl reset-failed rgs-regtest-freshness-check.service")
        server.succeed("systemctl start rgs-regtest-freshness-check.service")

    server.succeed(f"{base_system}/specialisation/noHttp/bin/switch-to-configuration switch")
    assert server.succeed("systemctl show -P LoadState rgs-regtest-http.service").strip() == "not-found"
    assert server.succeed("ss -Hltn sport = 18011").strip() == ""
    no_http_env = server.succeed("systemctl show -P Environment rgs-regtest")
    assert "RAPID_GOSSIP_SYNC_SERVER_BOUND_SYMLINKS_TO_SCOPE" not in no_http_env, no_http_env
    assert "RAPID_GOSSIP_SYNC_SERVER_SYMLINK_GRANULARITY_INTERVAL=3600" in no_http_env, no_http_env
    assert "RAPID_GOSSIP_SYNC_SERVER_ENABLE_V1=false" in no_http_env, no_http_env
    t_before = int(server.succeed("cat /var/lib/rgs-regtest/symlinks/update_time.txt").strip())
    server.succeed("journalctl --sync")
    no_http_pid_before = server.succeed("systemctl show -P MainPID rgs-regtest").strip()
    no_http_cursor = server.succeed("journalctl -u rgs-regtest -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
    assert no_http_cursor != "", "empty rgs journal cursor"
    server.succeed("sleep 1 && systemctl restart rgs-regtest.service")
    server.wait_until_succeeds(
        f"new=$(systemctl show -P MainPID rgs-regtest); [ \"$new\" != 0 ] && [ \"$new\" != {no_http_pid_before} ]",
        timeout=60,
    )
    no_http_new_pid = server.succeed("systemctl show -P MainPID rgs-regtest").strip()
    server.wait_until_succeeds(
        f"journalctl -u rgs-regtest _PID={no_http_new_pid} --after-cursor='{no_http_cursor}' | grep -q 'Sleeping until next snapshot capture'",
        timeout=600,
    )
    no_http_links = int(server.succeed("find /var/lib/rgs-regtest/symlinks/v2 -maxdepth 1 -name '*.bin' | wc -l").strip())
    assert no_http_links > 10000, no_http_links
    t_after = int(server.succeed("cat /var/lib/rgs-regtest/symlinks/update_time.txt").strip())
    assert t_after > t_before, (t_before, t_after)
    assert server.succeed("stat -c '%a %U %G' /var/lib/rgs-regtest").split() == ["750", "rgs-regtest", "rgs-regtest"]
    assert server.succeed(f"setpriv --reuid=nobody --regid=rgs-regtest --clear-groups head -c 4 {full} | xxd -p").strip() == "4c444b02"
    status, out = server.execute(f"setpriv --reuid=nobody --regid=nogroup --clear-groups head -c 4 {full} 2>&1")
    assert status != 0 and "Permission denied" in out, (status, out)
    server.succeed("systemctl start rgs-regtest-freshness-check.service")
  '';
}
