# Spec: specs/architecture.md: RGS UTXO spentness checking on regtest, covering splice grace, txid-verified exclusion, cached-grace degradation during bitcoind outage, recovery, and status/Prometheus output.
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
  name = "rgs-utxo-spentness";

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
          pruning = {
            enable = true;
            maxChannels = 1;
            checkUtxoSpentness = true;
            utxoRecheckSecs = 0;
            utxoExclusionDelayBlocks = 2;
          };
        };
      };
      virtualisation = {
        memorySize = 2048;
        diskSize = 4096;
      };
      systemd.services = lib.mapAttrs' (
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
      ]
      ++ config.systemd.services.rgs-regtest-postgresql.path;
    };

  testScript = ''
    import json
    import struct

    def cli(node, command):
        return json.loads(server.succeed(f"lightning-cli --network=regtest --lightning-dir=/var/lib/cln-{node} {command}"))

    btc = "runuser -u bitcoind-regtest -- bitcoin-cli -regtest -rpccookiefile=/run/bitcoind-regtest/cookie"
    psql = "runuser -u rgs-regtest-postgresql -- psql --host=/run/rgs-regtest-postgresql --dbname=rgs-regtest --tuples-only --no-align"
    http = "http://127.0.0.1:18011/snapshot/v2"
    snapshot_stats_path = "/var/lib/rgs-regtest/symlinks/snapshot_stats.json"
    utxo_stats_path = "/var/lib/rgs-regtest/symlinks/utxo_check_stats.json"
    pruned_full = "/var/lib/rgs-regtest/symlinks/v2/pruned/0.bin"
    full = "/var/lib/rgs-regtest/symlinks/v2/0.bin"

    def mine(n, address):
        server.succeed(f"{btc} generatetoaddress {n} {address}")

    def read_json(path):
        return json.loads(server.succeed(f"cat {path}"))

    def snapshot_scids(url):
        raw = server.succeed(f"curl -sSf {url} | od -An -tx1 -v").split()
        blob = bytes(int(b, 16) for b in raw)
        assert blob[:4] == b"LDK\x02", blob[:4]
        pos = 4 + 32 + 4

        def read_u8():
            nonlocal pos
            v = blob[pos]
            pos += 1
            return v

        def read_u16():
            nonlocal pos
            (v,) = struct.unpack_from(">H", blob, pos)
            pos += 2
            return v

        def read_u32():
            nonlocal pos
            (v,) = struct.unpack_from(">I", blob, pos)
            pos += 4
            return v

        def read_bigsize():
            nonlocal pos
            first = read_u8()
            if first < 0xFD:
                return first
            if first == 0xFD:
                return read_u16()
            if first == 0xFE:
                return read_u32()
            (v,) = struct.unpack_from(">Q", blob, pos)
            pos += 8
            return v

        def skip_vec():
            nonlocal pos
            n = read_u16()
            assert n < 0xFFFF, n
            pos += n

        default_feature_count = read_u8()
        for _ in range(default_feature_count):
            skip_vec()

        node_count = read_u32()
        for _ in range(node_count):
            lead = blob[pos]
            pos += 33
            if lead & (1 << 2):
                addr_count = read_u8()
                for _ in range(addr_count):
                    pos += read_u8()
            if ((lead >> 3) & 0x07) == 7:
                skip_vec()

        ann_count = read_u32()
        scids = set()
        prev_scid = 0
        for _ in range(ann_count):
            skip_vec()
            prev_scid += read_bigsize()
            scids.add(prev_scid)
            read_bigsize()
            node_b = read_bigsize()
            if node_b & (1 << 63):
                skip_vec()
        return scids

    def prom_samples(text):
        out = {}
        for line in text.splitlines():
            if not line or line.startswith("#"):
                continue
            metric, value = line.rsplit(" ", 1)
            out[metric] = value
        return out

    def restart_rgs():
        server.succeed("journalctl --sync")
        pid_before = server.succeed("systemctl show -P MainPID rgs-regtest").strip()
        cursor = server.succeed("journalctl -u rgs-regtest -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        server.succeed("systemctl restart rgs-regtest.service")
        server.wait_until_succeeds(
            f"new=$(systemctl show -P MainPID rgs-regtest); [ \"$new\" != 0 ] && [ \"$new\" != {pid_before} ]",
            timeout=60,
        )
        new_pid = server.succeed("systemctl show -P MainPID rgs-regtest").strip()
        server.wait_until_succeeds(
            f"journalctl -u rgs-regtest _PID={new_pid} --after-cursor='{cursor}' | grep -q 'Sleeping until next snapshot capture'",
            timeout=600,
        )
        server.succeed("journalctl --sync")
        return server.succeed(f"journalctl -u rgs-regtest _PID={new_pid} --after-cursor='{cursor}' -o cat")

    def kept_scids():
        return server.succeed(f"{psql} --command='SELECT short_channel_id FROM rgs_pruned_channels'").split()

    server.wait_for_unit("cln-alice.service")
    server.wait_for_unit("cln-bob.service")
    server.wait_for_unit("cln-charlie.service")
    for node in ["alice", "bob", "charlie"]:
        server.wait_until_succeeds(f"lightning-cli --network=regtest --lightning-dir=/var/lib/cln-{node} getinfo")

    alice_address = cli("alice", "newaddr bech32")["bech32"]
    mine(101, alice_address)
    server.wait_until_succeeds(
        "lightning-cli --network=regtest --lightning-dir=/var/lib/cln-alice getinfo | grep -q '\"blockheight\": 101'"
    )

    cli("alice", "connect ${nodes.charlie.id}@127.0.0.1:${toString nodes.charlie.port}")
    cli("alice", "-k fundchannel id=${nodes.charlie.id} amount=2000000 announce=true")
    cli("alice", "connect ${nodes.bob.id}@127.0.0.1:${toString nodes.bob.port}")
    cli("alice", "-k fundchannel id=${nodes.bob.id} amount=500000 announce=true")
    mine(6, alice_address)

    server.wait_until_succeeds(
        f"{psql} --command='SELECT count(*) FROM channel_announcements' | grep -qx 2",
        timeout=180,
    )
    server.wait_until_succeeds(
        f"{psql} --command='SELECT count(*) FROM (SELECT short_channel_id FROM channel_updates GROUP BY short_channel_id HAVING count(DISTINCT direction) = 2) t' | grep -qx 2",
        timeout=180,
    )
    server.wait_until_succeeds(f"test -e {pruned_full}", timeout=900)
    server.wait_until_succeeds("journalctl -u rgs-regtest | grep -q 'Sleeping until next snapshot capture'", timeout=60)

    charlie_scid = server.succeed(
        f"{psql} --command='SELECT short_channel_id FROM channel_announcements WHERE funding_amount_sats = 2000000'"
    ).strip()
    bob_scid = server.succeed(
        f"{psql} --command='SELECT short_channel_id FROM channel_announcements WHERE funding_amount_sats = 500000'"
    ).strip()
    assert charlie_scid and bob_scid and charlie_scid != bob_scid, (charlie_scid, bob_scid)

    if read_json(snapshot_stats_path)["candidate_channels"] != 2:
        restart_rgs()

    with subtest("initial snapshot keeps larger unspent alice-charlie channel and leaves stats unserved"):
        rgs_env = server.succeed("systemctl show -P Environment rgs-regtest")
        for needle in [
            "RAPID_GOSSIP_SYNC_SERVER_PRUNE_CHECK_UTXO_SPENTNESS=true",
            "RAPID_GOSSIP_SYNC_SERVER_UTXO_RECHECK_SECS=0",
            "RAPID_GOSSIP_SYNC_SERVER_UTXO_EXCLUSION_DELAY_BLOCKS=2",
            "RAPID_GOSSIP_SYNC_SERVER_UTXO_MAX_NEW_ABSENT_PCT=5",
        ]:
            assert needle in rgs_env, (needle, rgs_env)
        snap_stats = read_json(snapshot_stats_path)
        assert len(snap_stats) == 24, (len(snap_stats), snap_stats)
        assert snap_stats["candidate_channels"] == 2 and snap_stats["kept_channels"] == 1, snap_stats
        utxo_stats = read_json(utxo_stats_path)
        assert utxo_stats["utxo_check_enabled"] is True, utxo_stats
        assert utxo_stats["utxo_check_degraded"] is False, utxo_stats
        assert utxo_stats["utxo_mass_spend_breaker_tripped"] is False, utxo_stats
        assert utxo_stats["utxo_excluded_channels"] == 0, utxo_stats
        assert utxo_stats["utxo_absent_grace_channels"] == 0, utxo_stats
        assert kept_scids() == [charlie_scid], (kept_scids(), charlie_scid)
        assert snapshot_scids(f"{http}/pruned/0") == {int(charlie_scid)}
        assert snapshot_scids(f"{http}/0") == {int(charlie_scid), int(bob_scid)}
        code = server.succeed("curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:18011/utxo_check_stats.json")
        assert code == "404", code

    with subtest("closing alice-charlie keeps it eligible during 2-block grace window"):
        server.succeed("lightning-cli --network=regtest --lightning-dir=/var/lib/cln-alice close ${nodes.charlie.id}")
        server.wait_until_succeeds(
            f"{btc} getmempoolinfo | grep -q '\"size\": 1'",
            timeout=60,
        )
        mine(1, alice_address)
        server.wait_until_succeeds(
            f"{btc} getmempoolinfo | grep -q '\"size\": 0'",
            timeout=60,
        )
        restart_rgs()
        grace_stats = read_json(utxo_stats_path)
        assert grace_stats["utxo_check_degraded"] is False, grace_stats
        assert grace_stats["utxo_absent_grace_channels"] == 1, grace_stats
        assert grace_stats["utxo_excluded_channels"] == 0, grace_stats
        assert kept_scids() == [charlie_scid], (kept_scids(), charlie_scid)
        assert snapshot_scids(f"{http}/pruned/0") == {int(charlie_scid)}

    with subtest("after 2 more blocks alice-charlie is excluded and alice-bob enters pruned stream"):
        mine(2, alice_address)
        restart_rgs()
        excl_snap = read_json(snapshot_stats_path)
        assert excl_snap["candidate_channels"] == 2 and excl_snap["kept_channels"] == 1, excl_snap
        excl_utxo = read_json(utxo_stats_path)
        assert excl_utxo["utxo_check_degraded"] is False, excl_utxo
        assert excl_utxo["utxo_excluded_channels"] == 1, excl_utxo
        assert excl_utxo["utxo_absent_grace_channels"] == 0, excl_utxo
        assert excl_utxo["utxo_txid_refresh_blocks"] >= 1, excl_utxo
        assert kept_scids() == [bob_scid], (kept_scids(), bob_scid)
        assert snapshot_scids(f"{http}/pruned/0") == {int(bob_scid)}
        assert snapshot_scids(f"{http}/0") == {int(charlie_scid), int(bob_scid)}
        server.succeed(f"curl -sSf {http}/pruned/0 | cmp - {pruned_full}")
        server.succeed(f"curl -sSf {http}/0 | cmp - {full}")

    with subtest("bitcoind outage degrades cleanly, keeps cached exclusions and alice-bob, and freshness passes"):
        # Avoid systemctl mask --runtime, which NixOS's /etc/systemd/system shadows.
        server.succeed(
            "install -d -m 0755 /run/systemd/system/bitcoind-regtest.service.d && "
            "printf '[Unit]\\nConditionPathExists=!/run/block-bitcoind\\n' "
            "> /run/systemd/system/bitcoind-regtest.service.d/block.conf && "
            "touch /run/block-bitcoind && "
            "systemctl daemon-reload && "
            "systemctl stop bitcoind-regtest.service"
        )
        restart_rgs()
        assert server.succeed("systemctl is-active bitcoind-regtest.service || true").strip() != "active"
        degraded_utxo = read_json(utxo_stats_path)
        assert degraded_utxo["utxo_check_degraded"] is True, degraded_utxo
        assert degraded_utxo["utxo_excluded_channels"] == 1, degraded_utxo
        assert kept_scids() == [bob_scid], (kept_scids(), bob_scid)
        assert snapshot_scids(f"{http}/pruned/0") == {int(bob_scid)}
        server.succeed("systemctl start rgs-regtest-freshness-check.service")
        degraded_text = server.succeed("tender-stack status")
        assert (
            "rgs regtest warning: UTXO spentness check degraded; see journalctl -u rgs-regtest"
            in degraded_text
        ), degraded_text
        degraded_json = json.loads(server.succeed("tender-stack status --json"))
        unhealthy = {e["unit"]: e["reason"] for e in degraded_json["units"] + degraded_json["checks"] if not e["healthy"]}
        assert unhealthy == {"bitcoind-regtest.service": "not_active"}, unhealthy
        assert degraded_json["services"]["rgs"]["regtest"]["utxo_check_stats"]["utxo_check_degraded"] is True, degraded_json
        degraded_prom = prom_samples(server.succeed("tender-stack status --prometheus"))
        assert degraded_prom['tender_stack_rgs_utxo_check_degraded{network="regtest"}'] == "1", degraded_prom
        assert degraded_prom['tender_stack_rgs_utxo_excluded_channels{network="regtest"}'] == "1", degraded_prom
        print("=== degraded status text ===\n" + degraded_text)
        print("=== degraded status json utxo_check_stats ===\n" + json.dumps(degraded_json["services"]["rgs"]["regtest"]["utxo_check_stats"], indent=2))
        print("=== degraded prometheus utxo gauges ===")
        for k, v in sorted(degraded_prom.items()):
            if "utxo" in k:
                print(f"{k} {v}")

    with subtest("bitcoind recovery clears degraded flag and Prometheus exports utxo gauges"):
        server.succeed(
            "rm -f /run/block-bitcoind /run/systemd/system/bitcoind-regtest.service.d/block.conf && "
            "rmdir /run/systemd/system/bitcoind-regtest.service.d && "
            "systemctl daemon-reload && "
            "systemctl start bitcoind-regtest.service"
        )
        server.wait_until_succeeds(f"{btc} getblockcount", timeout=60)
        restart_rgs()
        recovered_utxo = read_json(utxo_stats_path)
        assert recovered_utxo["utxo_check_degraded"] is False, recovered_utxo
        assert recovered_utxo["utxo_excluded_channels"] == 1, recovered_utxo
        server.succeed("tender-stack status --check")
        recovered_prom = prom_samples(server.succeed("tender-stack status --prometheus"))
        assert recovered_prom['tender_stack_rgs_utxo_check_degraded{network="regtest"}'] == "0", recovered_prom
        assert recovered_prom['tender_stack_rgs_utxo_mass_spend_breaker_tripped{network="regtest"}'] == "0", recovered_prom
        assert recovered_prom['tender_stack_rgs_utxo_excluded_channels{network="regtest"}'] == "1", recovered_prom
        assert recovered_prom['tender_stack_rgs_utxo_absent_grace_channels{network="regtest"}'] == "0", recovered_prom
        assert recovered_prom['tender_stack_rgs_utxo_needs_backfill_channels{network="regtest"}'] == "0", recovered_prom
        assert 'tender_stack_rgs_utxo_check_duration_seconds{network="regtest"}' in recovered_prom, recovered_prom
        assert int(recovered_prom['tender_stack_rgs_utxo_last_tip_height{network="regtest"}']) >= 110, recovered_prom
        unpriv_status = json.loads(server.succeed("runuser -u nobody -- tender-stack status --json"))
        assert "permission denied" in unpriv_status["services"]["rgs"]["regtest"]["utxo_check_stats"]["error"], unpriv_status
  '';
}
