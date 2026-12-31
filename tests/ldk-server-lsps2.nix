# Spec: specs/ldk-server-fork.md: the LSP serves LSPS2 on regtest to LDK Node clients: LSPS0 discovery, JIT invoices, zero-conf open, coin-shortage logs, splices, client-contributed depth/RBF, queued JIT, and force-close.
{ module, package }:
let
  password = "test-only-password";

  # Test-only LDK Server nodes; the test writes each one's config before starting it.
  peers = [
    "client"
    "client2"
    "payer"
  ];

  minerPort = 18544;
  minerRpcPort = 18545;
in
{
  name = "ldk-server-lsps2";

  nodes.server =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      bitcoind = config.services.bitcoind.regtest;
    in
    {
      imports = [ module ];
      services.tender-stack.ldk-server.regtest = {
        enable = true;
        alias = "lsp-regtest";
        rpc.passwordFile = "/etc/ldk-server-regtest-rpc-password";
        # LSPS2 schedule (specs/ldk-server-fork.md).
        lsps2 = {
          enable = true;
          openingFeePpm = 10000;
          minOpeningFeeMsat = 0;
          minPaymentSizeMsat = 1010102;
          maxPaymentSizeMsat = 250000000;
          overProvisioningPpm = 1000000;
        };
      };
      environment.etc."ldk-server-regtest-rpc-password".text = password;
      virtualisation.memorySize = 2048;

      services.bitcoind = {
        # The module's bitcoind learns blocks and relays transactions only through this peer.
        regtest.extraCmdlineOptions = [ "-connect=127.0.0.1:${toString minerPort}" ];
        # Test-only: a second bitcoind, standing in for a network's block producer.
        miner = {
          enable = true;
          inherit (bitcoind) package;
          port = minerPort;
          rpc.port = minerRpcPort;
          extraCmdlineOptions = [
            "-regtest"
            "-bind=127.0.0.1"
          ];
        };
      };

      systemd.services =
        lib.genAttrs (map (p: "ldk-${p}") peers) (name: {
          serviceConfig = {
            Type = "notify";
            ExecStart = "${lib.getExe package} /var/lib/${name}/config.toml";
            StateDirectory = name;
          };
        })
        // {
          bitcoind-regtest = {
            wants = [ "bitcoind-miner.service" ];
            after = [ "bitcoind-miner.service" ];
          };
        };

      environment.systemPackages = [
        (pkgs.writeShellScriptBin "bitcoin-cli-miner" ''
          exec ${bitcoind.package}/bin/bitcoin-cli -regtest -datadir=/var/lib/bitcoind-miner -rpcport=${toString minerRpcPort} "$@"
        '')
      ]
      ++ map (
        p:
        pkgs.writeShellScriptBin "ldk-${p}" ''
          exec ${package}/bin/ldk-server-cli --config /var/lib/ldk-${p}/config.toml "$@"
        ''
      ) peers;
    };

  testScript = ''
    import json
    import shlex

    lsp = "ldk-server-cli-regtest"
    ports = {"client": (29735, 23536), "client2": (29737, 23538), "payer": (29736, 23537)}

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
    level = "Debug"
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

    server.wait_for_unit("ldk-server-regtest.service")
    server.wait_until_succeeds("bitcoin-cli-regtest getconnectioncount | grep -qx 1", timeout=60)
    server.succeed("bitcoin-cli-regtest generatetodescriptor 101 'raw(51)'")
    lsp_id = call(lsp, "get-node-info")["node_id"]

    start_peer("client", f"""
    [[liquidity.lsps_client]]
    node_pubkey = "{lsp_id}"
    address = "127.0.0.1:19735"
    trust_peer_0conf = true
    """,
    # A first receive, with no coins to reserve for fee bumping.
    node="anchor_per_channel_reserve_sats = 0")
    # Non-0conf client keeps LDK's default splice depth 6 while the LSP sets outbound=0, inbound=1.
    start_peer("client2", f"""
    [[liquidity.lsps_client]]
    node_pubkey = "{lsp_id}"
    address = "127.0.0.1:19735"
    trust_peer_0conf = false
    """,
    node="anchor_per_channel_reserve_sats = 0")
    start_peer("payer", "")

    def client_log(line):
        server.succeed(f"journalctl -u ldk-client -o cat | grep -F {shlex.quote(line)}")

    with subtest("LSPS0 lists LSPS2"):
        server.wait_until_succeeds("journalctl -u ldk-client -o cat | grep -F 'LSP protocols discovery complete.'")
        client_log(f"Discovered protocols for LSP {lsp_id}: [2]")

    with subtest("an unfunded LSP offers no JIT invoice"):
        assert call(lsp, "get-funding-coins")["confirmed_unlocked_count"] == 0
        status, out = server.execute("ldk-client bolt11-receive-via-jit-channel 1010102msat 2>&1")
        assert status != 0 and "Failed to request inbound liquidity." in out, out

    def mine(n, address=None):
        target = f"generatetoaddress {n} {address}" if address else f"generatetodescriptor {n} 'raw(51)'"
        server.succeed(f"bitcoin-cli-regtest {target}")

    def fund(cli):
        mine(1, call(cli, "onchain-receive")["address"])

    def channels(cli):
        return call(cli, "list-channels")["channels"]

    def payments(cli):
        return call(cli, "list-payments").get("list", [])

    def lsp_log(line):
        server.wait_until_succeeds(f"journalctl -u ldk-server-regtest -o cat | grep -F {shlex.quote(line)}", timeout=60)

    def pay(amount_msat, client="ldk-client"):
        """The payer pays a fresh JIT invoice of the client's."""
        invoice = call(client, f"bolt11-receive-via-jit-channel {amount_msat}msat")["invoice"]
        return call("ldk-payer", f"bolt11-send {invoice}")["payment_id"]

    def outcome(payment):
        server.wait_until_succeeds(
            f"ldk-payer list-payments | grep -A20 '\"payment_id\": \"{payment}\"' | grep -q -E 'SUCCEEDED|FAILED'", timeout=120
        )
        return next(p for p in payments("ldk-payer") if p["payment_id"] == payment)["status"]

    def the_channel():
        [channel] = channels("ldk-client")
        return channel

    def wait_log(unit, line):
        server.wait_until_succeeds(f"journalctl -u {unit} -o cat | grep -F {shlex.quote(line)}", timeout=60)

    def wait_log_re(unit, pattern):
        print(
            server.wait_until_succeeds(
                f"journalctl -u {unit} -o cat | grep -E {shlex.quote(pattern)}",
                timeout=60,
            )
            .splitlines()[-1]
        )

    def mine_with(txid, n):
        """Mines n blocks once txid is in the mempool."""
        server.wait_until_succeeds(f"bitcoin-cli-regtest getmempoolentry {txid}", timeout=60)
        mine(n)

    def broadcast_splice(nth):
        """The txid of the LSP's nth splice, once broadcast."""
        # LDK logs one of two lines, depending on whether the client's tx_signatures arrive before the LSP's own.
        txids = (
            "journalctl -u ldk-server-regtest -o cat"
            " | grep -oE 'Broadcasting (signed interactive funding transaction|interactively funded transaction with txid) [0-9a-f]{64}'"
            " | grep -oE '[0-9a-f]{64}$'"
        )
        server.wait_until_succeeds(f"[ $({txids} | wc -l) -ge {nth} ]", timeout=60)
        return server.succeed(f"{txids} | sed -n {nth}p").strip()

    def splice_tx(txid):
        """The fee a splice pays and the LSP's change from it, once it is in the mempool."""
        server.wait_until_succeeds(f"bitcoin-cli-regtest getmempoolentry {txid}", timeout=60)
        fee = json.loads(server.succeed(f"bitcoin-cli-regtest getmempoolentry {txid}"))["fees"]["base"]
        tx = json.loads(server.succeed(f"bitcoin-cli-regtest getrawtransaction {txid} 1"))
        [change] = [o["value"] for o in tx["vout"] if o["scriptPubKey"]["type"] == "witness_v0_keyhash"]
        fee, change = round(fee * 1e8), round(change * 1e8)
        print(f"splice {txid}: pays {fee} sat, leaves the LSP {change} sat of change")
        return fee, change

    def splice_amounts(nth, before):
        """The LSP's computed amount for its nth splice, and how much the channel grew by it."""
        computed = int(server.succeed(
            "journalctl -u ldk-server-regtest -o cat | grep -oE 'Splicing [0-9]+sats into channel'"
            f" | sed -n {nth}p | grep -oE '[0-9]+'"
        ))
        grown = the_channel()["channel_value_sats"] - before
        print(f"splice {nth}: the LSP computed {computed} sat, the channel grew {grown} sat")
        return computed, grown

    def lsp_wallet_synced():
        """Waits for the LSP's on-chain wallet to sync after now, so it sees the coins just mined."""
        now = int(server.succeed("date +%s"))
        server.wait_until_succeeds(
            f"[ $({lsp} get-node-info | grep -o '\"latest_onchain_wallet_sync_timestamp\": [0-9]*' | grep -o '[0-9]*$') -gt {now} ]",
            timeout=120,
        )

    def splice_txids(unit="ldk-server-regtest"):
        """All interactively funded txids logged by unit so far, in order."""
        out = server.succeed(
            f"journalctl -u {unit} -o cat"
            " | grep -oE 'Broadcasting (signed interactive funding transaction|interactively funded transaction with txid) [0-9a-f]{64}'"
            " | grep -oE '[0-9a-f]{64}$' || true"
        )
        return [line.strip() for line in out.splitlines() if line.strip()]

    def wait_next_splice(seen, unit="ldk-server-regtest"):
        """Waits for unit to broadcast a splice txid not in seen, records and returns it."""
        found = []

        def check(_):
            new = [t for t in splice_txids(unit) if t not in seen]
            if new:
                found.append(new[0])
                return True
            return False

        retry(check, timeout_seconds=60)
        txid = found[0]
        seen.add(txid)
        return txid

    def has_log(unit, line):
        # Avoid grep -q under pipefail: early exit can SIGPIPE journalctl (141) and mask a match.
        status, _ = server.execute(f"journalctl -u {unit} -o cat | grep -F -- {shlex.quote(line)} >/dev/null")
        assert status in (0, 1), (unit, line, status)
        return status == 0

    def mempool_fee_sats(txid):
        server.wait_until_succeeds(f"bitcoin-cli-regtest getmempoolentry {txid}", timeout=60)
        return round(json.loads(server.succeed(f"bitcoin-cli-regtest getmempoolentry {txid}"))["fees"]["base"] * 1e8)

    with subtest("setup: the LSP and the payer hold coins, the payer a channel to the LSP"):
        fund(lsp)
        fund("ldk-payer")
        mine(101)
        server.wait_until_succeeds(f"{lsp} get-balances | grep -q '\"spendable_onchain_balance_sats\": [1-9]'", timeout=120)
        server.wait_until_succeeds("ldk-payer get-balances | grep -q '\"spendable_onchain_balance_sats\": [1-9]'", timeout=120)
        server.succeed(f"ldk-payer open-channel {lsp_id} 127.0.0.1:19735 1000000sat")
        retry(lambda _: [c.get("funding_txo") is not None for c in channels("ldk-payer")] == [True], timeout_seconds=60)
        [opened] = channels("ldk-payer")
        mine_with(opened["funding_txo"]["txid"], 6)
        server.wait_until_succeeds("ldk-payer list-channels | grep -q '\"is_usable\": true'", timeout=120)

    with subtest("a payment below the schedule's minimum gets no invoice"):
        status, out = server.execute("ldk-client bolt11-receive-via-jit-channel 1010101msat 2>&1")
        assert status != 0 and "Failed to request inbound liquidity." in out, out
        client_log(f"Skipping LSP {lsp_id}'s JIT offer as the payment of 1010101msat doesn't meet LSP limits (min: 1010102msat, max: 250000000msat)")

    with subtest("at the minimum, a JIT invoice through the LSP, at 1% of the payment"):
        invoice = call("ldk-client", "bolt11-receive-via-jit-channel 1010102msat")["invoice"]
        decoded = call("ldk-client", f"decode-invoice {invoice}")
        client_id = call("ldk-client", "get-node-info")["node_id"]
        assert decoded["destination"] == client_id, decoded
        assert decoded["amount_msat"] == 1010102, decoded
        hops = [h for r in decoded["route_hints"] for h in r["hop_hints"]]
        assert [h["node_id"] for h in hops] == [lsp_id], hops
        client_log(f"Choosing liquidity offer from LSP {lsp_id}, will pay 10102msat in total LSP fees")
        assert call(lsp, "get-funding-coins")["active_lsps2_buy_reservations_count"] == 1

    with subtest("first receive, at the minimum: a zero-conf zero-fee channel"):
        assert outcome(pay(1010102)) == "SUCCEEDED"
        wait_log_re(
            "ldk-server-regtest",
            r"INFO .*LSPS2 buy [0-9]+ served \(open\): needed=2000sats, confirmed_unlocked=0sats \(count=0, largest=0sats\)$",
        )
        channel = the_channel()
        assert channel["channel_value_sats"] == 2000, channel
        assert channel["confirmations"] == 0 and channel["is_usable"], channel
        assert channel["feerate_sat_per_1000_weight"] == 0, channel
        assert channel["channel_type"]["40"]["name"] == "AnchorZeroFeeCommitments", channel
        # The client holds the payment less the fee, and the LSP the over-provisioning.
        assert channel["outbound_capacity_msat"] == 1000000, channel
        assert channel["counterparty_outbound_htlc_maximum_msat"] == 1000000, channel
        [received] = payments("ldk-client")
        assert received["amount_msat"] == 1000000, received
        assert received["kind"]["kind"]["bolt11"]["counterparty_skimmed_fee_msat"] == 10102, received

    with subtest("a buy before the LSP's change confirms: rejected before invoice creation"):
        coins = call(lsp, "get-funding-coins")
        assert coins["confirmed_unlocked_count"] == 0 and coins["unconfirmed_change_sats"] > 0, coins
        status, out = server.execute("ldk-client bolt11-receive-via-jit-channel 1010102msat 2>&1")
        assert status != 0 and "Failed to request inbound liquidity." in out, out
        assert the_channel()["channel_value_sats"] == 2000

    with subtest("a second receive splices in; both lock at once and the payment completes unconfirmed"):
        mine(1)
        lsp_wallet_synced()
        height = int(server.succeed("bitcoin-cli-regtest getblockcount"))
        payment = pay(1010102)
        wait_log("ldk-server-regtest", "Splicing 2000sats into channel")
        wait_log_re(
            "ldk-server-regtest",
            r"INFO .*LSPS2 buy [0-9]+ served \(splice\): needed=2000sats, confirmed_unlocked=0sats \(count=0, largest=0sats\)$",
        )
        wait_log("ldk-server-regtest", "to our peer upon exchanging tx_signatures")
        # ldk-node locks a trusted peer's splices on a zero-conf channel at once (specs/upstream-evidence.md).
        wait_log("ldk-client", "to our peer upon exchanging tx_signatures")
        splice = broadcast_splice(1)
        fee, change = splice_tx(splice)
        assert outcome(payment) == "SUCCEEDED"
        assert int(server.succeed("bitcoin-cli-regtest getblockcount")) == height
        mine_with(splice, 6)
        # The channel grows 2 sat beyond the LSP's amount (specs/upstream-evidence.md).
        assert splice_amounts(1, 2000) == (2000, 2002)
        assert fee == 251, fee
        channel = the_channel()
        assert channel["channel_value_sats"] == 4002, channel
        assert channel["outbound_capacity_msat"] == 2000000, channel
        # The client's in-flight limit follows the splice: the value less the 354 sat it requires the LSP to keep.
        assert channel["counterparty_unspendable_punishment_reserve"] == 354, channel
        assert channel["counterparty_outbound_htlc_maximum_msat"] == 3648000, channel
        assert len(payments("ldk-client")) == 2

    with subtest("a receive above the first channel's value splices in and is paid"):
        lsp_wallet_synced()
        payment = pay(3030304)
        wait_log("ldk-server-regtest", "Splicing 6000sats into channel")
        wait_log_re(
            "ldk-server-regtest",
            r"INFO .*LSPS2 buy [0-9]+ served \(splice\): needed=6000sats, confirmed_unlocked=0sats \(count=0, largest=0sats\)$",
        )
        splice = broadcast_splice(2)
        fee, rest = splice_tx(splice)
        mine_with(splice, 6)
        assert outcome(payment) == "SUCCEEDED"
        assert splice_amounts(2, 4002) == (6000, 6002)
        assert fee == 251, fee
        assert change - rest == 6253, (change, rest)
        channel = the_channel()
        assert channel["channel_value_sats"] == 10004, channel
        assert channel["outbound_capacity_msat"] == 5000000, channel
        assert channel["counterparty_outbound_htlc_maximum_msat"] == 9650000, channel
        received = next(p for p in payments("ldk-client") if p["kind"]["kind"]["bolt11"]["counterparty_skimmed_fee_msat"] == 30304)
        assert received["amount_msat"] == 3000000 and received["status"] == "SUCCEEDED", received
        assert len(payments("ldk-client")) == 3

    def mempool(cli):
        return json.loads(server.succeed(f"{cli} getrawmempool true"))

    def mine_at_miner(n):
        """Mines on the second bitcoind only, then waits for the LSP's to follow."""
        server.succeed(f"bitcoin-cli-miner generatetodescriptor {n} 'raw(51)'")
        tip = server.succeed("bitcoin-cli-miner getbestblockhash").strip()
        server.wait_until_succeeds(f"bitcoin-cli-regtest getbestblockhash | grep -qx {tip}", timeout=60)
        return tip

    def closing_balances(field, kind):
        """The LSP's balances of that kind from the closed channel."""
        return [
            body
            for b in call(lsp, "get-balances")[field]
            for k, body in b["balance_type"].items()
            if k == kind and body.get("channel_id") == closing["channel_id"]
        ]

    def closing_balance(field, kind):
        """The one such balance, once there is one."""
        retry(lambda _: closing_balances(field, kind) != [], timeout_seconds=120)
        [balance] = closing_balances(field, kind)
        return balance

    with subtest("the LSP force-closes: its zero-fee commitment and P2A child reach the miner by P2P and confirm"):
        tip = server.succeed("bitcoin-cli-regtest getbestblockhash").strip()
        server.wait_until_succeeds(f"bitcoin-cli-miner getbestblockhash | grep -qx {tip}", timeout=60)
        lsp_wallet_synced()
        [closing] = [c for c in channels(lsp) if c["counterparty_node_id"] == client_id]
        assert closing["force_close_spend_delay"] == 144, closing
        assert call(lsp, "get-balances")["total_anchor_channels_reserve_sats"] == 2 * 25000
        server.succeed(f"{lsp} force-close-channel {closing['user_channel_id']} {client_id}")
        server.wait_until_succeeds("bitcoin-cli-miner getmempoolinfo | grep -q '\"size\": 2,'", timeout=60)
        package = mempool("bitcoin-cli-miner")
        [commitment] = [t for t, e in package.items() if e["depends"] == []]
        [child] = [t for t, e in package.items() if e["depends"] == [commitment]]
        assert package[commitment]["fees"]["base"] == 0 and package[child]["fees"]["base"] > 0, package
        tx = json.loads(server.succeed(f"bitcoin-cli-miner getrawtransaction {commitment} 1"))
        assert tx["version"] == 3, tx
        funding = closing["funding_txo"]
        assert [(i["txid"], i["vout"]) for i in tx["vin"]] == [(funding["txid"], funding["vout"])], tx
        # A 0-sat P2A anchor, the client's 5,000 sat and the LSP's 5,004.
        outputs = [(o["scriptPubKey"]["type"], round(o["value"] * 1e8)) for o in tx["vout"]]
        assert outputs == [("anchor", 0), ("witness_v0_keyhash", 5000), ("witness_v0_scripthash", 5004)], outputs
        assert tx["vout"][0]["scriptPubKey"]["hex"] == "51024e73", tx
        tip = mine_at_miner(1)
        assert json.loads(server.succeed(f"bitcoin-cli-miner getblock {tip} 1"))["tx"][1:] == [commitment, child]
        confirmed_at = int(server.succeed("bitcoin-cli-miner getblockcount"))

    with subtest("after its delay, the LSP sweeps its side of the commitment"):
        awaiting = closing_balance("lightning_balances", "claimable_awaiting_confirmations")
        assert awaiting["amount_satoshis"] == 5004, awaiting
        assert awaiting["confirmation_height"] == confirmed_at + 143, awaiting
        assert call(lsp, "get-balances")["total_anchor_channels_reserve_sats"] == 25000
        lsp_wallet_synced()
        before = call(lsp, "get-balances")["total_onchain_balance_sats"]
        mine_at_miner(awaiting["confirmation_height"] - confirmed_at)
        sweep = closing_balance("pending_balances_from_channel_closures", "broadcast_awaiting_confirmation")["latest_spending_txid"]
        server.wait_until_succeeds(f"bitcoin-cli-miner getmempoolentry {sweep}", timeout=60)
        tip = mine_at_miner(1)
        swept = json.loads(server.succeed(f"bitcoin-cli-miner getrawtransaction {sweep} 1 {tip}"))
        assert [(i["txid"], i["vout"]) for i in swept["vin"]] == [(commitment, 2)], swept
        [output] = swept["vout"]
        swept_at = int(server.succeed("bitcoin-cli-miner getblockcount"))
        mine_at_miner(5)

        retry(
            lambda _: all(
                b.get("channel_id") != closing["channel_id"]
                for x in call(lsp, "get-balances")["lightning_balances"]
                for b in x["balance_type"].values()
            ),
            timeout_seconds=120,
        )
        # LDK lists a confirmed sweep until it prunes it, thousands of blocks later.
        done = closing_balance("pending_balances_from_channel_closures", "awaiting_threshold_confirmations")
        assert (done["latest_spending_txid"], done["confirmation_height"], done["amount_satoshis"]) == (sweep, swept_at, 5004), done
        lsp_wallet_synced()
        after = call(lsp, "get-balances")["total_onchain_balance_sats"]
        assert after - before == round(output["value"] * 1e8), (before, after, output)

    wait_log("ldk-client2", "LSP protocols discovery complete.")
    client2_id = call("ldk-client2", "get-node-info")["node_id"]
    seen_splices = set(splice_txids())

    with subtest("a buy when the LSP holds only its anchor reserve: rejected at quote time and pre-drain invoice fails back on paid promotion"):
        pre_drain_invoice = call("ldk-client2", "bolt11-receive-via-jit-channel 1010102msat")["invoice"]
        drain_addr = call("ldk-client2", "onchain-receive")["address"]
        drain_txid = call(lsp, f"onchain-send {drain_addr} all")["txid"]
        mine_with(drain_txid, 1)
        lsp_wallet_synced()
        server.wait_until_succeeds("ldk-client2 get-balances | grep -q '\"spendable_onchain_balance_sats\": [1-9]'", timeout=120)
        assert call(lsp, "get-balances")["spendable_onchain_balance_sats"] == 0
        coins = call(lsp, "get-funding-coins")
        assert coins["confirmed_unlocked_sats"] == 25000 and coins["unconfirmed_change_sats"] == 0, coins
        status, out = server.execute("ldk-client2 bolt11-receive-via-jit-channel 1010102msat 2>&1")
        assert status != 0 and "Failed to request inbound liquidity." in out, out
        assert outcome(call("ldk-payer", f"bolt11-send {pre_drain_invoice}")["payment_id"]) == "FAILED"
        wait_log_re(
            "ldk-server-regtest",
            rf"INFO .*Failing LSPS2 buy [0-9]+ of {client2_id} back on paid promotion: InsufficientSpendableReserve$",
        )
        assert channels("ldk-client2") == []

    with subtest("depth-0 LSP-only splice refuses RBF on both sides"):
        # Four confirmed coins keep n_total / 4 >= 1 for ldk-client's reopen while ldk-client2 is established (ldk-node src/liquidity/service/reservations.rs:786).
        for _ in range(4):
            fund(lsp)
        mine(101)
        server.wait_until_succeeds(f"{lsp} get-balances | grep -q '\"spendable_onchain_balance_sats\": [1-9]'", timeout=120)
        lsp_wallet_synced()
        p_open = pay(1010102, "ldk-client2")
        retry(lambda _: [c.get("funding_txo") is not None for c in channels("ldk-client2")] == [True], timeout_seconds=60)
        [c2] = channels("ldk-client2")
        mine_with(c2["funding_txo"]["txid"], 6)
        server.wait_until_succeeds("ldk-client2 list-channels | grep -q '\"is_usable\": true'", timeout=120)
        assert outcome(p_open) == "SUCCEEDED"
        lsp_wallet_synced()

        p_lsp_splice = pay(1010102, "ldk-client2")
        lsp_splice = wait_next_splice(seen_splices)
        wait_log("ldk-server-regtest", f"Sending splice_locked txid {lsp_splice} to our peer upon exchanging tx_signatures")
        wait_log("ldk-client2", f"Received splice_locked txid {lsp_splice} from our peer")
        assert not has_log("ldk-client2", f"Sending splice_locked txid {lsp_splice}")
        [c2] = channels("ldk-client2")
        assert c2["channel_value_sats"] == 2000, c2

        [lsp_c2] = [c for c in channels(lsp) if c["counterparty_node_id"] == client2_id]
        status, out = server.execute(f"{lsp} bump-channel-funding-fee {lsp_c2['user_channel_id']} {client2_id} 2>&1")
        assert status != 0 and "Lightning Error" in out, (status, out)
        wait_log("ldk-server-regtest", "Failed to RBF channel: no pending splice it may replace")

        status, out = server.execute(f"ldk-client2 bump-channel-funding-fee {c2['user_channel_id']} {lsp_id} 2>&1")
        assert status != 0 and "Lightning Error" in out, (status, out)
        wait_log("ldk-client2", "Failed to RBF channel: no pending splice it may replace")

        mine_with(lsp_splice, 6)
        assert outcome(p_lsp_splice) == "SUCCEEDED"
        retry(lambda _: channels("ldk-client2")[0]["channel_value_sats"] == 4002, timeout_seconds=60)

    with subtest("client-contributed splice waits for 1 conf on LSP and accepts client RBF"):
        [c2] = channels("ldk-client2")
        before_c2 = c2["channel_value_sats"]
        server.succeed(f"ldk-client2 splice-in {c2['user_channel_id']} {lsp_id} 5000sat")
        tx1 = wait_next_splice(seen_splices)
        fee1 = mempool_fee_sats(tx1)
        assert not has_log("ldk-server-regtest", f"Sending splice_locked txid {tx1}")
        assert not has_log("ldk-client2", f"Sending splice_locked txid {tx1}")

        server.succeed(f"ldk-client2 bump-channel-funding-fee {c2['user_channel_id']} {lsp_id}")
        tx2 = wait_next_splice(seen_splices)
        assert tx2 != tx1, (tx1, tx2)
        fee2 = mempool_fee_sats(tx2)
        assert fee2 > fee1, (fee1, fee2)
        assert tx1 not in mempool("bitcoin-cli-regtest")
        assert not has_log("ldk-server-regtest", f"Sending splice_locked txid {tx2}")
        assert not has_log("ldk-client2", f"Sending splice_locked txid {tx2}")

        mine_with(tx2, 1)
        wait_log("ldk-server-regtest", f"Sending splice_locked txid {tx2}")
        wait_log("ldk-client2", f"Received splice_locked txid {tx2} from our peer")
        assert not has_log("ldk-client2", f"Sending splice_locked txid {tx2}")
        assert channels("ldk-client2")[0]["channel_value_sats"] == before_c2
        rbf_refusals_before = int(
            server.succeed(
                "journalctl -u ldk-client2 -o cat | grep -Fc 'Failed to RBF channel: no pending splice it may replace' || true"
            ).strip()
        )
        status, out = server.execute(f"ldk-client2 bump-channel-funding-fee {c2['user_channel_id']} {lsp_id} 2>&1")
        assert status != 0 and "Lightning Error" in out, (status, out)
        server.wait_until_succeeds(
            f"[ $(journalctl -u ldk-client2 -o cat | grep -Fc 'Failed to RBF channel: no pending splice it may replace') -eq {rbf_refusals_before + 1} ]",
            timeout=60,
        )

        mine(5)
        wait_log("ldk-client2", f"Sending splice_locked txid {tx2}")
        retry(lambda _: channels("ldk-client2")[0]["channel_value_sats"] == before_c2 + 5002, timeout_seconds=60)

    with subtest("client splice-out waits for 1 conf on LSP while a JIT buy queues and completes once it locks"):
        retry(lambda _: channels("ldk-client") == [], timeout_seconds=60)
        lsp_wallet_synced()
        assert outcome(pay(3030304)) == "SUCCEEDED"
        mine(1)
        lsp_wallet_synced()
        c1 = the_channel()
        before_c1 = c1["channel_value_sats"]
        assert before_c1 == 6000, c1

        server.succeed(f"ldk-client splice-out {c1['user_channel_id']} {lsp_id} 1000sat")
        splice_out_tx = wait_next_splice(seen_splices)
        splice_out_fee = mempool_fee_sats(splice_out_tx)
        wait_log("ldk-client", f"Sending splice_locked txid {splice_out_tx} to our peer upon exchanging tx_signatures")
        wait_log("ldk-server-regtest", f"Received splice_locked txid {splice_out_tx} from our peer")
        wait_log("ldk-server-regtest", f"Waiting for enough confirmations to send splice_locked txid {splice_out_tx}")
        assert not has_log("ldk-server-regtest", f"Sending splice_locked txid {splice_out_tx}")
        assert the_channel()["channel_value_sats"] == before_c1

        queued = pay(1010102)
        wait_log("ldk-server-regtest", "Deferring LSPS2 buy")
        wait_log("ldk-server-regtest", "already has a negotiated splice or local splice contribution")
        assert next(p for p in payments("ldk-payer") if p["payment_id"] == queued)["status"] == "PENDING"
        assert not has_log("ldk-server-regtest", f"Sending splice_locked txid {splice_out_tx}")

        height = int(server.succeed("bitcoin-cli-regtest getblockcount"))
        mine_with(splice_out_tx, 1)
        wait_log("ldk-server-regtest", f"Sending splice_locked txid {splice_out_tx}")
        queued_tx = wait_next_splice(seen_splices)
        assert queued_tx != splice_out_tx
        wait_log("ldk-server-regtest", f"Sending splice_locked txid {queued_tx} to our peer upon exchanging tx_signatures")
        wait_log("ldk-client", f"Sending splice_locked txid {queued_tx} to our peer upon exchanging tx_signatures")
        assert outcome(queued) == "SUCCEEDED"
        assert int(server.succeed("bitcoin-cli-regtest getblockcount")) == height + 1
        retry(
            lambda _: the_channel()["channel_value_sats"] == before_c1 - 1000 - splice_out_fee + 2002,
            timeout_seconds=60,
        )
  '';
}
