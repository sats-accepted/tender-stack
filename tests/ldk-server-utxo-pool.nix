# Spec: specs/ldk-server-fork.md: UTXO pool CLI, least-privilege systemd timer, ConditionPathExists skip health, requireTokenFile enforcement, pairing token notice, and concurrent post-split LSPS2 buys on regtest.
{ module, package }:
let
  password = "test-only-password";
  tokenFile = "/run/utxo-pool-secrets/lsps2-token";
  peers = [
    "payer"
    "unauth"
    "client1"
    "client2"
  ];
in
{
  name = "ldk-server-utxo-pool";

  nodes.server =
    {
      lib,
      pkgs,
      ...
    }:
    {
      imports = [ module ];
      services.tender-stack = {
        status.enable = true;
        ldk-server.regtest = {
          enable = true;
          alias = "lsp-utxo-pool";
          rpc.passwordFile = "/etc/ldk-server-regtest-rpc-password";
          lsps2 = {
            enable = true;
            openingFeePpm = 10000;
            minOpeningFeeMsat = 0;
            minPaymentSizeMsat = 1010102;
            maxPaymentSizeMsat = 250000000;
            overProvisioningPpm = 1000000;
            requireTokenFile = tokenFile;
          };
          utxoPool = {
            enable = true;
            minUtxoCount = 3;
            targetUtxoCount = 16;
            targetUtxoSats = 500000;
            maxFeeRateSatPerVb = 25;
            maxTotalFeeSats = 1000;
            maxDailyFeeSats = 1000;
            allowSplitLastConfirmedCoin = true;
            interval = "5m";
          };
        };
      };
      environment.etc."ldk-server-regtest-rpc-password".text = password;
      virtualisation.memorySize = 2048;
      # Keep the background timer from racing the explicit manual subtests on `server`.
      systemd.timers.tender-stack-utxo-pool-regtest.timerConfig.OnActiveSec = lib.mkForce "1h";

      systemd.services = {
        # Generated per boot so the LSPS2 token never enters /nix/store.
        utxo-pool-test-token = {
          requiredBy = [ "ldk-server-regtest.service" ];
          before = [ "ldk-server-regtest.service" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            UMask = "0077";
          };
          script = ''
            mkdir -p ${dirOf tokenFile}
            od -An -N16 -tx1 /dev/urandom | tr -d ' \n' > ${tokenFile}
          '';
        };
      }
      // lib.genAttrs (map (p: "ldk-${p}") peers) (name: {
        serviceConfig = {
          Type = "notify";
          ExecStart = "${lib.getExe package} /var/lib/${name}/config.toml";
          StateDirectory = name;
        };
      });

      environment.systemPackages = map (
        p:
        pkgs.writeShellScriptBin "ldk-${p}" ''
          exec ${package}/bin/ldk-server-cli --config /var/lib/ldk-${p}/config.toml "$@"
        ''
      ) peers;
    };

  nodes.timerBoot =
    {
      lib,
      ...
    }:
    {
      imports = [ module ];
      services.tender-stack = {
        status.enable = true;
        ldk-server.regtest = {
          enable = true;
          alias = "lsp-timer-boot";
          rpc.passwordFile = "/etc/ldk-server-regtest-rpc-password";
          lsps2 = {
            enable = true;
            openingFeePpm = 10000;
            minOpeningFeeMsat = 0;
            minPaymentSizeMsat = 1010102;
            maxPaymentSizeMsat = 250000000;
            overProvisioningPpm = 1000000;
          };
          utxoPool = {
            enable = true;
            targetUtxoSats = 500000;
            maxFeeRateSatPerVb = 25;
            interval = "3s";
          };
        };
      };
      environment.etc."ldk-server-regtest-rpc-password".text = password;
      virtualisation.memorySize = 1024;
      # Hold ldk-server back at first boot so the timer genuinely triggers before macaroon/tls.crt exist.
      systemd.services.ldk-server-regtest.wantedBy = lib.mkForce [ ];
      systemd.timers.tender-stack-utxo-pool-regtest.timerConfig = {
        OnActiveSec = lib.mkForce "1s";
        AccuracySec = lib.mkForce "1s";
        RandomizedDelaySec = lib.mkForce "0";
      };
    };

  testScript = ''
    import json
    import shlex

    lsp = "ldk-server-cli-regtest"
    pool_unit = "tender-stack-utxo-pool-regtest.service"
    pool_timer = "tender-stack-utxo-pool-regtest.timer"
    macaroon_path = "/var/lib/ldk-server-regtest/regtest/macaroons/utxo-split.macaroon"
    revoked_path = "/var/lib/ldk-server-regtest/regtest/macaroons/.utxo-split-revoked"
    status_file = "/var/lib/tender-stack-utxo-pool-regtest/last-run.json"
    ports = {
        "payer": (29736, 23537),
        "unauth": (29737, 23538),
        "client1": (29738, 23539),
        "client2": (29739, 23540),
    }

    def call(cli, args):
        return json.loads(server.succeed(f"{cli} {args}"))

    def mine(n, address=None):
        target = f"generatetoaddress {n} {address}" if address else f"generatetodescriptor {n} 'raw(51)'"
        server.succeed(f"bitcoin-cli-regtest {target}")

    def fund(cli):
        mine(1, call(cli, "onchain-receive")["address"])

    def lsp_wallet_synced():
        now = int(server.succeed("date +%s"))
        server.wait_until_succeeds(
            f"[ $({lsp} get-node-info | grep -o '\"latest_onchain_wallet_sync_timestamp\": [0-9]*' | grep -o '[0-9]*$') -gt {now} ]",
            timeout=120,
        )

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
    level = "Debug"
    log_to_file = false
    [bitcoind]
    rpc_address = "127.0.0.1:18443"
    rpc_user = "{user}"
    rpc_password = "{secret}"
    {liquidity}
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

    def status_json(expected_code=0):
        code, out = server.execute("tender-stack status --json --check")
        assert code == expected_code, (code, out)
        return json.loads(out)

    def status_prom():
        return server.succeed("tender-stack status --prometheus")

    def prom_sample(text, metric):
        matches = [
            line.rsplit(" ", 1)[1]
            for line in text.splitlines()
            if line.startswith((metric + " ", metric + "{"))
        ]
        return matches[0] if matches else None

    def channels(cli):
        return call(cli, "list-channels")["channels"]

    def payments(cli):
        return call(cli, "list-payments").get("list", [])

    def outcome(payment):
        server.wait_until_succeeds(
            f"ldk-payer list-payments | grep -A20 '\"payment_id\": \"{payment}\"' | grep -q -E 'SUCCEEDED|FAILED'",
            timeout=120,
        )
        return next(p for p in payments("ldk-payer") if p["payment_id"] == payment)["status"]

    start_all()
    server.wait_for_unit("ldk-server-regtest.service")
    server.wait_for_unit(pool_timer)
    server.wait_until_succeeds(f"{lsp} get-node-info")
    server.wait_until_succeeds(f"test -f {macaroon_path} && test -f /var/lib/ldk-server-regtest/tls.crt")
    lsps2_token = server.succeed(f"cat {shlex.quote('${tokenFile}')}").strip()
    assert len(lsps2_token) == 32, len(lsps2_token)
    lsp_id = call(lsp, "get-node-info")["node_id"]

    with subtest("timer fires on first boot before macaroon exists, skips cleanly, then runs autonomously after ldk-server starts"):
        timerBoot.wait_for_unit(pool_timer)
        timerBoot.wait_until_succeeds(
            f"[ \"$(systemctl show -P ConditionResult {pool_unit})\" = no ] && "
            f"[ \"$(systemctl show -P ConditionTimestampMonotonic {pool_unit})\" -gt 0 ]",
            timeout=30,
        )
        boot_rep = json.loads(timerBoot.succeed("tender-stack status --json"))
        boot_check = next(c for c in boot_rep["checks"] if c["unit"] == pool_unit)
        assert boot_check["healthy"] is True and boot_check["state"] == "skipped" and boot_check["reason"] is None, boot_check
        boot_prom = timerBoot.succeed("tender-stack status --prometheus")
        assert f'tender_stack_check_healthy{{unit="{pool_unit}",timer="{pool_timer}"}} 1' in boot_prom, boot_prom
        assert prom_sample(boot_prom, "tender_stack_lsps2_utxo_pool_blocked") is None, boot_prom

        timerBoot.succeed("systemctl start ldk-server-regtest.service")
        timerBoot.wait_until_succeeds(f"test -f {macaroon_path} && test -f /var/lib/ldk-server-regtest/tls.crt", timeout=60)
        timerBoot.wait_until_succeeds(f"test -f {status_file}", timeout=30)
        timer_rec = json.loads(timerBoot.succeed(f"cat {status_file}"))
        assert timer_rec["outcome"] == "skipped" and timer_rec["skip_reason"] == "InsufficientOversizedCoins", timer_rec
        after_rep = json.loads(timerBoot.succeed("tender-stack status --json --check"))
        after_check = next(c for c in after_rep["checks"] if c["unit"] == pool_unit)
        assert after_check["healthy"] is True and after_check["state"] == "ok", after_check

    with subtest("utxo-pool unit hardening, least-privilege macaroon, and security score"):
        print(server.succeed(f"systemd-analyze security --no-pager --threshold=12 {pool_unit}"))
        assert server.succeed(f"systemctl show -P DynamicUser {pool_unit}").strip() == "yes"
        assert server.succeed(f"systemctl show -P RestrictAddressFamilies {pool_unit}").split() == ["AF_INET", "AF_INET6"]
        assert server.succeed("stat -c '%a %U' /var/lib/ldk-server-regtest").split() == ["700", "ldk-server-regtest"]
        assert server.succeed("stat -c '%a %U' /var/lib/ldk-server-regtest/keys_mnemonic").split() == ["600", "ldk-server-regtest"]
        server.fail("runuser -u nobody -- cat /var/lib/ldk-server-regtest/keys_mnemonic")
        out = json.loads(server.succeed(
            "${package}/bin/ldk-server-cli --base-url 127.0.0.1:13536 "
            f"--macaroon-file {macaroon_path} --tls-cert /var/lib/ldk-server-regtest/tls.crt "
            "get-funding-coins"
        ))
        assert out["confirmed_unlocked_count"] == 0, out
        addr = call(lsp, "onchain-receive")["address"]
        code, err = server.execute(
            "${package}/bin/ldk-server-cli --base-url 127.0.0.1:13536 "
            f"--macaroon-file {macaroon_path} --tls-cert /var/lib/ldk-server-regtest/tls.crt "
            f"onchain-send {addr} 10000sat 2>&1"
        )
        assert code != 0 and ("Authorization" in err or "permission" in err.lower() or "denied" in err.lower()), (code, err)

    with subtest("empty pool skip marks blocked=1; inspect, dry-run, feerate cap, real split, pending skip, and sufficient skip"):
        mine(101)
        server.succeed(f"systemctl start {pool_unit}")
        rec = json.loads(server.succeed(f"cat {status_file}"))
        assert rec["outcome"] == "skipped" and rec["skip_reason"] == "InsufficientOversizedCoins" and rec["blocked"] is True, rec
        prom = status_prom()
        assert prom_sample(prom, "tender_stack_lsps2_utxo_pool_blocked") == "1", prom

        fund(lsp)
        mine(101)
        server.wait_until_succeeds(f"{lsp} get-balances | grep -q '\"spendable_onchain_balance_sats\": [1-9]'", timeout=120)
        lsp_wallet_synced()

        inspect_text = server.succeed("tender-stack utxo-pool --inspect")
        assert "Confirmed unlocked: 1 coins," in inspect_text, inspect_text
        inspect_json = json.loads(server.succeed("tender-stack utxo-pool --inspect --json"))
        assert inspect_json["funding_coins"]["confirmed_unlocked_count"] == 1, inspect_json

        dry_text = server.succeed("tender-stack utxo-pool --dry-run")
        assert "DRY RUN (no transaction signed or broadcast)" in dry_text, dry_text
        dry_json = json.loads(server.succeed("tender-stack utxo-pool --dry-run --json"))
        assert dry_json["outcome"] == "dry_run" and dry_json["dry_run"] is True and dry_json["skipped"] is False, dry_json
        assert dry_json["eligible_outputs_created"] >= 6, dry_json
        assert json.loads(server.succeed("bitcoin-cli-regtest getrawmempool")) == []
        assert call(lsp, "get-funding-coins")["confirmed_unlocked_count"] == 1

        cap_json = json.loads(server.succeed(
            f"tender-stack utxo-pool --max-total-fee-sats 500 --status-file {status_file} --json"
        ))
        assert cap_json["outcome"] == "skipped" and cap_json["skip_reason"] == "TotalFeeExceedsCap" and cap_json["blocked"] is True, cap_json
        assert json.loads(server.succeed("bitcoin-cli-regtest getrawmempool")) == []
        assert prom_sample(status_prom(), "tender_stack_lsps2_utxo_pool_blocked") == "1"

        code, out = server.execute("tender-stack utxo-pool --max-fee-rate-sat-per-vb 100 2>&1")
        assert code == 1 and "exceeds server" in out, (code, out)

        server.succeed(f"systemctl start {pool_unit}")
        rec = json.loads(server.succeed(f"cat {status_file}"))
        assert rec["outcome"] == "broadcast" and rec["blocked"] is False and rec["txid"], rec
        split_txid = rec["txid"]
        server.wait_until_succeeds(f"bitcoin-cli-regtest getmempoolentry {split_txid}", timeout=60)

        rep = status_json(0)
        ldk_facts = rep["services"]["ldk-server"]["regtest"]
        assert ldk_facts["funding_coins"]["pending_self_split_txid"] == split_txid, ldk_facts
        assert ldk_facts["utxo_pool"]["blocked"] is False, ldk_facts
        prom = status_prom()
        assert prom_sample(prom, "tender_stack_lsps2_pending_split_age_blocks") == "0", prom
        assert prom_sample(prom, "tender_stack_lsps2_utxo_pool_blocked") == "0", prom

        server.succeed(f"systemctl start {pool_unit}")
        rec = json.loads(server.succeed(f"cat {status_file}"))
        assert rec["outcome"] == "skipped" and rec["skip_reason"] == "PendingSplitInFlight" and rec["blocked"] is False, rec
        assert prom_sample(status_prom(), "tender_stack_lsps2_utxo_pool_blocked") == "0"

        mine(1)
        lsp_wallet_synced()
        coins = call(lsp, "get-funding-coins")
        assert coins["confirmed_unlocked_count"] >= 6, coins
        assert coins.get("pending_self_split_txid") is None, coins
        prom = status_prom()
        assert prom_sample(prom, "tender_stack_lsps2_pending_split_age_blocks") is None, prom
        assert int(prom_sample(prom, "tender_stack_lsps2_confirmed_utxo_count")) >= 6, prom

        server.succeed(f"systemctl start {pool_unit}")
        rec = json.loads(server.succeed(f"cat {status_file}"))
        assert rec["outcome"] == "skipped" and rec["skip_reason"] == "SufficientUtxos" and rec["blocked"] is False, rec
        assert prom_sample(status_prom(), "tender_stack_lsps2_utxo_pool_blocked") == "0"

    with subtest("unprivileged status stays healthy, reports permission error on utxo_pool, and leaks no secret"):
        code, out = server.execute("runuser -u nobody -- tender-stack status --json 2>&1")
        assert code == 0 and "panicked" not in out, (code, out)
        unpriv = json.loads(out)
        assert unpriv["healthy"] is True, unpriv
        assert unpriv["services"]["ldk-server"]["regtest"]["utxo_pool"]["error"] == "permission denied (run as root)", unpriv
        unpriv_prom = server.succeed("runuser -u nobody -- tender-stack status --prometheus")
        assert prom_sample(unpriv_prom, "tender_stack_lsps2_utxo_pool_blocked") is None, unpriv_prom
        mac_hex = server.succeed(f"cat {macaroon_path}").strip()
        admin_hex = server.succeed("cat /var/lib/ldk-server-regtest/regtest/macaroons/admin.macaroon").strip()
        words = server.succeed("cat /var/lib/ldk-server-regtest/keys_mnemonic").split()
        for secret in [lsps2_token, mac_hex, admin_hex, "${password}", " ".join(words[:3])]:
            assert secret and secret not in out and secret not in unpriv_prom, "a secret leaked"

    with subtest("fail-then-revoke ConditionPathExists yields healthy skipped check and omits blocked gauge"):
        server.succeed("systemctl stop ldk-server-regtest.service")
        server.fail(f"systemctl start {pool_unit}")
        failed_rep = status_json(1)
        check_entry = next(c for c in failed_rep["checks"] if c["unit"] == pool_unit)
        assert check_entry["healthy"] is False and check_entry["reason"] == "failed", check_entry

        server.succeed("systemctl start ldk-server-regtest.service")
        server.wait_until_succeeds(f"{lsp} get-node-info")
        macaroons = call(lsp, "list-macaroons")["macaroons"]
        split_root = next(m for m in macaroons if m["name"] == "utxo-split")
        server.succeed(f"{lsp} revoke-macaroon {split_root['id']}")
        server.succeed(f"test ! -e {macaroon_path} && test -f {revoked_path}")

        server.succeed(f"systemctl start {pool_unit}")
        skipped_rep = status_json(0)
        check_entry = next(c for c in skipped_rep["checks"] if c["unit"] == pool_unit)
        assert check_entry["healthy"] is True and check_entry["state"] == "skipped" and check_entry["reason"] is None, check_entry
        assert skipped_rep["services"]["ldk-server"]["regtest"]["utxo_pool"] == {
            "skipped": True,
            "reason": "unit condition not met (utxo-split.macaroon or tls.crt absent; check first-boot startup, .utxo-split-revoked, or root-name collision)",
        }, skipped_rep
        assert prom_sample(status_prom(), "tender_stack_lsps2_utxo_pool_blocked") is None

        server.succeed(f"rm -f {revoked_path} && systemctl restart ldk-server-regtest.service")
        server.wait_until_succeeds(f"test -f {macaroon_path}")
        server.wait_until_succeeds(f"{lsp} get-node-info")
        server.succeed(f"systemctl start {pool_unit}")
        recovered_rep = status_json(0)
        check_entry = next(c for c in recovered_rep["checks"] if c["unit"] == pool_unit)
        assert check_entry["healthy"] is True and check_entry["state"] == "ok", check_entry

    with subtest("pairing token notice, disabled-split refusal, requireTokenFile enforcement, and concurrent post-split buys"):
        pairing_text = server.succeed("tender-stack status --pairing --check")
        assert "# Note: LSPS2 token authentication is enabled" in pairing_text, pairing_text
        assert lsps2_token not in pairing_text, "LSPS2 token leaked into pairing text"
        pairing_json = json.loads(server.succeed("tender-stack status --pairing --json --check"))
        assert pairing_json["pairing"][0]["lsps2_token_required"] is True, pairing_json
        assert lsps2_token not in json.dumps(pairing_json), "LSPS2 token leaked into pairing JSON"

        start_peer("payer", "")
        code, err = server.execute(
            "tender-stack utxo-pool --cli-bin ${package}/bin/ldk-server-cli --config /var/lib/ldk-payer/config.toml 2>&1"
        )
        assert code == 1 and "enabled = false" in err and "enable [utxo_pool]" in err, (code, err)

        start_peer("unauth", f"""
    [[liquidity.lsps_client]]
    node_pubkey = "{lsp_id}"
    address = "127.0.0.1:19735"
    token = "wrong-token"
    trust_peer_0conf = true
    """, node="anchor_per_channel_reserve_sats = 0")

        for name in ["client1", "client2"]:
            start_peer(name, f"""
    [[liquidity.lsps_client]]
    node_pubkey = "{lsp_id}"
    address = "127.0.0.1:19735"
    token = "{lsps2_token}"
    trust_peer_0conf = true
    """, node="anchor_per_channel_reserve_sats = 0")

        for unit in ["ldk-unauth", "ldk-client1", "ldk-client2"]:
            server.wait_until_succeeds(f"journalctl -u {unit} -o cat | grep -F 'LSP protocols discovery complete.'", timeout=60)

        fund("ldk-payer")
        mine(101)
        server.wait_until_succeeds("ldk-payer get-balances | grep -q '\"spendable_onchain_balance_sats\": [1-9]'", timeout=120)
        server.succeed(f"ldk-payer open-channel {lsp_id} 127.0.0.1:19735 1000000sat")
        retry(lambda _: [c.get("funding_txo") is not None for c in channels("ldk-payer")] == [True], timeout_seconds=60)
        [opened] = channels("ldk-payer")
        server.wait_until_succeeds(f"bitcoin-cli-regtest getmempoolentry {opened['funding_txo']['txid']}", timeout=60)
        mine(6)
        server.wait_until_succeeds("ldk-payer list-channels | grep -q '\"is_usable\": true'", timeout=120)
        lsp_wallet_synced()

        code, out = server.execute("ldk-unauth bolt11-receive-via-jit-channel 1010102msat 2>&1")
        assert code != 0 and "Failed to request inbound liquidity." in out, (code, out)

        height = int(server.succeed("bitcoin-cli-regtest getblockcount"))
        inv1 = call("ldk-client1", "bolt11-receive-via-jit-channel 1010102msat")["invoice"]
        inv2 = call("ldk-client2", "bolt11-receive-via-jit-channel 1010102msat")["invoice"]
        assert call(lsp, "get-funding-coins")["active_lsps2_buy_reservations_count"] == 2
        p1 = call("ldk-payer", f"bolt11-send {inv1}")["payment_id"]
        p2 = call("ldk-payer", f"bolt11-send {inv2}")["payment_id"]
        assert outcome(p1) == "SUCCEEDED"
        assert outcome(p2) == "SUCCEEDED"
        assert int(server.succeed("bitcoin-cli-regtest getblockcount")) == height
        assert len(channels("ldk-client1")) == 1 and len(channels("ldk-client2")) == 1

    with subtest("persisted rolling 24h fee budget blocks excess splits across restart"):
        drain_addr = call("ldk-payer", "onchain-receive")["address"]
        drain_txid = call(lsp, f"onchain-send {drain_addr} all")["txid"]
        server.wait_until_succeeds(f"bitcoin-cli-regtest getmempoolentry {drain_txid}", timeout=60)
        fund(lsp)
        mine(101)
        lsp_wallet_synced()
        coins = call(lsp, "get-funding-coins")
        assert coins["rolling_24h_split_fees_sats"] > 0, coins
        server.succeed(f"systemctl start {pool_unit}")
        rec = json.loads(server.succeed(f"cat {status_file}"))
        assert rec["outcome"] == "skipped" and rec["skip_reason"] == "DailyFeeBudgetExceeded" and rec["blocked"] is True, rec
        assert prom_sample(status_prom(), "tender_stack_lsps2_utxo_pool_blocked") == "1"
  '';
}
