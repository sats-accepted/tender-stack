# Spec: specs/deployment-and-bootstrap.md: tender-stack status on the full LSP profile on regtest, healthy and with each failure it must report.
{ module }:
let
  disk = "/mnt/backup";
in
{
  name = "status";

  nodes.server = {
    imports = [ module ];
    services.tender-stack.profiles.fullLsp = {
      enable = true;
      network = "regtest";
      backupDir = disk;
      lsps2 = {
        openingFeePpm = 10000;
        minOpeningFeeMsat = 0;
        minPaymentSizeMsat = 1010102;
        maxPaymentSizeMsat = 250000000;
        overProvisioningPpm = 1000000;
      };
    };
    virtualisation = {
      memorySize = 2048;
      diskSize = 4096;
      emptyDiskImages = [ 1024 ];
      fileSystems.${disk} = {
        device = "/dev/vdb";
        fsType = "ext4";
        autoFormat = true;
        options = [ "nofail" ];
      };
    };
  };

  testScript = ''
    import json

    PG = "vss-regtest-postgresql"
    CHECK = f"{PG}-backup-check"
    TIMER_PATH = "/org/freedesktop/systemd1/unit/" + f"{CHECK}.timer".replace("-", "_2d").replace(".", "_2e")


    def report(expected_status, mode="--check"):
        status, out = server.execute(f"tender-stack status --json {mode}")
        assert status == expected_status, (status, out)
        return json.loads(out)


    def unhealthy(result):
        return {e["unit"]: e["reason"] for e in result["units"] + result["checks"] if not e["healthy"]}


    def last_trigger():
        reply = server.succeed(
            f"busctl --json=short get-property org.freedesktop.systemd1 {TIMER_PATH} "
            "org.freedesktop.systemd1.Timer LastTriggerUSecMonotonic"
        )
        return json.loads(reply)["data"]


    def cursor():
        return server.succeed("journalctl -n0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()


    def logged(since, text):
        server.wait_until_succeeds(f"journalctl -u {CHECK}.service --after-cursor='{since}' | grep -q '{text}'", timeout=150)


    start_all()
    server.wait_for_unit("multi-user.target")
    for unit in ["bitcoind-regtest", "esplora-regtest", "vss-server-regtest", "ldk-server-regtest", PG]:
        server.wait_for_unit(f"{unit}.service")

    with subtest("not ready during initial block download while --check passes"):
        # Units are active before block 1, but bitcoind is in IBD and electrs has not opened HTTP yet.
        server.succeed("tender-stack status --check")
        status, out = server.execute("tender-stack status --ready")
        assert status == 1, (status, out)
        assert "readiness: not ready\n" in out, out
        assert "bitcoind regtest: initial block download in progress" in out, out
        not_ready = report(1, "--ready")
        assert not_ready["healthy"] is True, not_ready
        assert not_ready["ready"] is False, not_ready
        codes = {(item["subject"], item["code"]) for item in not_ready["not_ready"]}
        assert ("bitcoind regtest", "bitcoind_ibd") in codes, not_ready
        assert ("esplora regtest", "probe_error") in codes, not_ready

    # electrs serves HTTP only once bitcoind has left IBD.
    server.wait_until_succeeds("bitcoin-cli-regtest generatetodescriptor 1 'raw(51)'")
    server.wait_for_open_port(3002)
    server.wait_until_succeeds("ldk-server-cli-regtest get-node-info")

    with subtest("healthy after the check's timer fires"):
        since = cursor()
        # Re-arms OnActiveSec, now that the cluster is up.
        server.succeed(f"systemctl restart {CHECK}.timer")
        logged(since, "Finished Check")
        assert last_trigger() > 0
        result = report(0)
        assert result["healthy"] is True and unhealthy(result) == {}, result
        assert "route_overlaps" not in result and "route_overlaps_error" not in result, result
        entry = next(c for c in result["checks"] if c["unit"] == f"{CHECK}.service")
        assert entry["last_trigger_monotonic"] == last_trigger(), entry
        services = result["services"]
        bitcoind = services["bitcoind"]["regtest"]
        assert (bitcoind["chain"], bitcoind["blocks"], bitcoind["headers"]) == ("regtest", 1, 1), bitcoind
        assert bitcoind["initial_block_download"] is False, bitcoind
        assert services["esplora"]["regtest"]["tip_height"] >= 1, services
        backup = services["vss-server"]["regtest"]["backup"]
        assert backup["status_code"] == 0 and backup["last"]["type"] == "full", backup
        node = services["ldk-server"]["regtest"]
        assert len(node["node"]["node_id"]) == 66, node
        assert node["channels"] == {"count": 0}, node
        assert node["balances"]["total_lightning_balance_sats"] == 0, node
        assert node["funding_coins"]["confirmed_unlocked_count"] == 0, node
        assert node["funding_coins"]["active_lsps2_buy_reservations_count"] == 0, node
        server.succeed("tender-stack status --check | grep -E '^vss-server-regtest.service +active +ok$'")
        server.wait_until_succeeds("tender-stack status --ready | grep -qx 'readiness: ready'", timeout=60)
        ready = report(0, "--ready")
        assert ready["healthy"] is True and ready["ready"] is True and ready["not_ready"] == [], ready

    with subtest("a stopped cluster under a running server"):
        server.succeed(f"systemctl stop {PG}.service")
        server.succeed("systemctl is-active vss-server-regtest.service")
        result = report(1)
        assert unhealthy(result) == {f"{PG}.service": "not_active"}, result
        ready_stopped = report(1, "--ready")
        assert ready_stopped["ready"] is False, ready_stopped
        assert any(
            item["subject"] == f"{PG}.service" and item["code"] == "unit_unhealthy"
            for item in ready_stopped["not_ready"]
        ), ready_stopped
        server.succeed(f"systemctl start {PG}.service")
        report(0)

    with subtest("a failed check"):
        # Moved, not recreated: the cluster's unit holds a bind of the directory itself.
        server.succeed(f"mv ${disk}/{PG} ${disk}/aside && touch ${disk}/{PG}")
        server.fail(f"systemctl start {CHECK}.service")
        result = report(1)
        assert unhealthy(result) == {f"{CHECK}.service": "failed"}, result
        server.succeed(f"rm ${disk}/{PG} && mv ${disk}/aside ${disk}/{PG}")
        server.succeed(f"systemctl start {CHECK}.service")
        report(0)

    with subtest("a trigger that fails on the missing disk"):
        mount = server.succeed("systemd-escape -p --suffix=mount ${disk}").strip()
        server.succeed(f"systemctl stop {mount}")
        server.succeed(f"mkdir -p /run/systemd/system/{mount}.d && printf '[Mount]\\nType=xfs\\n' > /run/systemd/system/{mount}.d/broken.conf && systemctl daemon-reload")
        since = cursor()
        server.succeed(f"systemctl restart {CHECK}.timer")
        logged(since, "Dependency failed for Check")
        server.succeed(f"systemctl is-active {PG}.service {CHECK}.timer")
        shown = server.succeed(f"systemctl show -P ActiveState -P Result {CHECK}.service").split()
        assert sorted(shown) == ["inactive", "success"], shown
        result = report(1)
        assert unhealthy(result) == {f"{CHECK}.service": "dependency_failed_trigger"}, result

        server.succeed(f"rm -r /run/systemd/system/{mount}.d && systemctl daemon-reload && systemctl start {mount}")
        # The mount's return alone clears nothing: the next completed run does.
        assert unhealthy(report(1)) == {f"{CHECK}.service": "dependency_failed_trigger"}
        server.succeed(f"systemctl start {CHECK}.service")
        report(0)

    with subtest("an unprivileged user gets a report and no secret"):
        status, out = server.execute("runuser -u nobody -- tender-stack status --json 2>&1")
        assert status == 0 and "panicked" not in out, (status, out)
        result = json.loads(out)
        assert result["healthy"] is True, result
        assert result["ready"] is False, result
        assert "error" in result["services"]["bitcoind"]["regtest"], result
        assert "error" in result["services"]["ldk-server"]["regtest"]["node"], result
        ready_status, ready_out = server.execute("runuser -u nobody -- tender-stack status --ready --json 2>&1")
        assert ready_status == 1 and "panicked" not in ready_out, (ready_status, ready_out)
        ready_result = json.loads(ready_out)
        assert ready_result["healthy"] is True and ready_result["ready"] is False, ready_result
        assert any(item["code"] == "probe_error" for item in ready_result["not_ready"]), ready_result
        cookie = server.succeed("cat /run/bitcoind-regtest/cookie").strip().split(":", 1)[1]
        password = server.succeed("cat /var/lib/ldk-server-regtest-rpc-password/password").strip()
        words = server.succeed("cat /var/lib/ldk-server-regtest/keys_mnemonic").split()
        for secret in [cookie, password, " ".join(words[:3])]:
            assert secret and secret not in out and secret not in ready_out, "a secret is in the report"

    with subtest("pairing output emits copy-pasteable endpoints"):
        node_id = json.loads(server.succeed("tender-stack status --json"))["services"]["ldk-server"]["regtest"]["node"]["node_id"]
        pairing_text = server.succeed("tender-stack status --pairing --check")
        expected_lines = [
            "# regtest",
            "ESPLORA_URL=http://127.0.0.1:3002",
            "VSS_URL=http://127.0.0.1:18080/vss",
            f"LSP_NODE_ID={node_id}",
            "LSP_ADDRESS=127.0.0.1:19735",
            f"LSP_PEER={node_id}@127.0.0.1:19735",
        ]
        assert pairing_text.strip().splitlines() == expected_lines, pairing_text
        pairing_json = json.loads(server.succeed("tender-stack status --pairing --json --check"))
        assert pairing_json == {
            "healthy": True,
            "pairing": [
                {
                    "network": "regtest",
                    "esplora": "http://127.0.0.1:3002",
                    "vss": "http://127.0.0.1:18080/vss",
                    "rgs": None,
                    "rgs_pruned": None,
                    "lsp_address": "127.0.0.1:19735",
                    "lsp_node_id": node_id,
                    "lsp_peer": f"{node_id}@127.0.0.1:19735",
                    "lsps2_token_required": False,
                }
            ],
        }, pairing_json
        unpriv_pairing = server.succeed("runuser -u nobody -- tender-stack status --pairing")
        assert "LSP_NODE_ID=" not in unpriv_pairing and "LSP_PEER=" not in unpriv_pairing, unpriv_pairing
        assert "ESPLORA_URL=http://127.0.0.1:3002" in unpriv_pairing, unpriv_pairing
        assert "LSP_ADDRESS=127.0.0.1:19735" in unpriv_pairing, unpriv_pairing
  '';
}
