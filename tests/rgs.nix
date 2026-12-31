# Spec: specs/architecture.md: RGS on regtest, taking a public channel's gossip from a CLN node and writing a v2 snapshot of it.
{ module }:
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
      imports = [ module ];
      services.tender-stack.rgs.regtest = {
        enable = true;
        peers = [ "${nodes.alice.id}@127.0.0.1:${toString nodes.alice.port}" ];
        backup = {
          enable = true;
          directory = "/var/backups/rgs-regtest-postgresql";
        };
      };
      specialisation.noHttp.configuration.services.tender-stack.rgs.regtest.http.enable = false;
      virtualisation.memorySize = 2048;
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
    import time

    def cli(node, command):
        return json.loads(server.succeed(f"lightning-cli --network=regtest --lightning-dir=/var/lib/cln-{node} {command}"))

    btc = "runuser -u bitcoind-regtest -- bitcoin-cli -regtest -rpccookiefile=/run/bitcoind-regtest/cookie"

    def mine(n, address):
        server.succeed(f"{btc} generatetoaddress {n} {address}")

    server.wait_for_unit("cln-alice.service")
    server.wait_for_unit("cln-bob.service")
    server.wait_until_succeeds("lightning-cli --network=regtest --lightning-dir=/var/lib/cln-alice getinfo")
    server.wait_until_succeeds("lightning-cli --network=regtest --lightning-dir=/var/lib/cln-bob getinfo")
    assert cli("alice", "getinfo")["id"] == "${nodes.alice.id}"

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
    # Each generation links every 3-hour timestamp since 2022.
    server.wait_until_succeeds("test -e /var/lib/rgs-regtest/symlinks/v2/0.bin", timeout=900)
    # Without the filter, a generation logs about 43,000 lines, whatever their wording.
    lines = int(server.succeed("journalctl -u rgs-regtest -o cat | wc -l"))
    assert lines < 2000, lines
    server.wait_until_succeeds("journalctl -u rgs-regtest | grep -q 'Sleeping until next snapshot capture'", timeout=60)
    server.succeed("journalctl -u rgs-regtest | grep -q 'Symlinking dummy: '")
    server.succeed(
        "journalctl -u rgs-regtest | grep -q "
        "'Persisting 18446744073709551615-second snapshot: .* (3 messages, 1 announcements, 2 updates'"
    )

    psql = "runuser -u rgs-regtest-postgresql -- psql --host=/run/rgs-regtest-postgresql --dbname=rgs-regtest --tuples-only --no-align"
    assert server.succeed(f"{psql} --command='SELECT count(*) FROM channel_announcements'").strip() == "1"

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
    # The reference timestamp a client asks for next exists for v2 too.
    server.succeed(f"test -s /var/lib/rgs-regtest/symlinks/v2/{reference}.bin")
    server.succeed(f"test -s /var/lib/rgs-regtest/symlinks/{reference}.bin")

    # Served as ldk-node asks: `<server url>/<timestamp>`, with no suffix.
    http = "http://127.0.0.1:18011/snapshot/v2"
    server.wait_for_open_port(18011)
    server.succeed(f"curl -sSf {http}/0 | cmp - {full}")
    server.succeed(f"curl -sSf -o /dev/null {http}/{reference}")
    for path in ["/snapshot/v2/1", "/snapshot/v2/0.bin", "/snapshot/0", "/"]:
        code = server.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' http://127.0.0.1:18011{path}")
        assert code == "404", (path, code)
    server.wait_until_succeeds("journalctl -u rgs-regtest-http | grep -q '\"GET /snapshot/v2/0 HTTP/1.1\" 200'")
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
    assert "no snapshot after" in fc_log and "maxAge 14400s" in fc_log, fc_log

    server.succeed("mv /var/lib/rgs-regtest/symlinks/update_time.txt.bak /var/lib/rgs-regtest/symlinks/update_time.txt")
    server.succeed(f"touch -d '@{orig_runtime_mtime}' /run/rgs-regtest")
    server.succeed("systemctl reset-failed rgs-regtest-freshness-check.service")
    server.succeed("systemctl start rgs-regtest-freshness-check.service")

    server.wait_for_unit("rgs-regtest-freshness-check.timer")
    assert "OnCalendar=hourly" in server.succeed("systemctl cat rgs-regtest-freshness-check.timer")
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

    server.succeed("/run/current-system/specialisation/noHttp/bin/switch-to-configuration switch")
    assert server.succeed("systemctl show -P LoadState rgs-regtest-http.service").strip() == "not-found"
    assert server.succeed("ss -Hltn sport = 18011").strip() == ""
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
    t_after = int(server.succeed("cat /var/lib/rgs-regtest/symlinks/update_time.txt").strip())
    assert t_after > t_before, (t_before, t_after)
    assert server.succeed("stat -c '%a %U %G' /var/lib/rgs-regtest").split() == ["750", "rgs-regtest", "rgs-regtest"]
    assert server.succeed(f"setpriv --reuid=nobody --regid=rgs-regtest --clear-groups head -c 4 {full} | xxd -p").strip() == "4c444b02"
    status, out = server.execute(f"setpriv --reuid=nobody --regid=nogroup --clear-groups head -c 4 {full} 2>&1")
    assert status != 0 and "Permission denied" in out, (status, out)
    server.succeed("systemctl start rgs-regtest-freshness-check.service")
  '';
}
