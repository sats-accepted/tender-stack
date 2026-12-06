# Spec 05: the LSP serves LSPS2 on regtest to an LDK Node client: LSPS0 discovery, JIT invoices, a zero-conf open, then splices.
{ module, package }:
let
  # Test-only: share/rpcauth/rpcauth.py ldk-server-regtest test-only-password
  password = "test-only-password";
  passwordHMAC = "266fe04e9f20108a8feb5865ffc98f12$3ed5180ede73841c49950caf2af0bc19e890c76efcbba8ae00f93c76e699e2b5";

  # Test-only LDK Server nodes; the test writes each one's config before starting it.
  peers = [
    "client"
    "payer"
  ];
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
      inherit (config.services.lsp.bitcoind.regtest) rpc;
    in
    {
      imports = [ module ];
      services.lsp.ldk-server.regtest = {
        enable = true;
        alias = "lsp-regtest";
        rpc = {
          inherit passwordHMAC;
          passwordFile = "/etc/ldk-server-regtest-rpc-password";
        };
        # Spec 05's schedule.
        lsps2 = {
          openingFeePpm = 10000;
          minOpeningFeeMsat = 0;
          minPaymentSizeMsat = 1010102;
          maxPaymentSizeMsat = 250000000;
          overProvisioningPpm = 1000000;
        };
      };
      environment.etc."ldk-server-regtest-rpc-password".text = password;
      virtualisation.memorySize = 2048;

      systemd.services = lib.genAttrs (map (p: "ldk-${p}") peers) (name: {
        serviceConfig = {
          Type = "notify";
          ExecStart = "${lib.getExe package} /var/lib/${name}/config.toml";
          StateDirectory = name;
        };
      });

      environment.systemPackages = [
        (pkgs.writeShellScriptBin "bitcoin-cli-regtest" ''
          exec ${bitcoind.package}/bin/bitcoin-cli -regtest -rpcport=${toString rpc.port} -rpccookiefile=${rpc.cookieFile} "$@"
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
    """
        server.succeed(f"mkdir -p /var/lib/ldk-{name} && cat > /var/lib/ldk-{name}/config.toml << 'EOF'\n{config}\nEOF")
        server.succeed(f"systemctl start ldk-{name}")

    server.wait_for_unit("ldk-server-regtest.service")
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
    start_peer("payer", "")

    def client_log(line):
        server.succeed(f"journalctl -u ldk-client -o cat | grep -F {shlex.quote(line)}")

    with subtest("LSPS0 lists LSPS2"):
        server.wait_until_succeeds("journalctl -u ldk-client -o cat | grep -F 'LSP protocols discovery complete.'")
        client_log(f"Discovered protocols for LSP {lsp_id}: [2]")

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

    def pay(amount_msat):
        """The payer pays a fresh JIT invoice of the client's."""
        invoice = call("ldk-client", f"bolt11-receive-via-jit-channel {amount_msat}msat")["invoice"]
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

    def lsp_wallet_synced():
        """Waits for the LSP's on-chain wallet to sync after now, so it sees the coins just mined."""
        now = int(server.succeed("date +%s"))
        server.wait_until_succeeds(
            f"[ $({lsp} get-node-info | grep -o '\"latest_onchain_wallet_sync_timestamp\": [0-9]*' | grep -o '[0-9]*$') -gt {now} ]",
            timeout=120,
        )

    with subtest("setup: the LSP and the payer hold coins, the payer a channel to the LSP"):
        fund(lsp)
        fund("ldk-payer")
        mine(101)
        server.wait_until_succeeds(f"{lsp} get-balances | grep -q '\"spendable_onchain_balance_sats\": [1-9]'", timeout=120)
        server.wait_until_succeeds("ldk-payer get-balances | grep -q '\"spendable_onchain_balance_sats\": [1-9]'", timeout=120)
        server.succeed(f"ldk-payer open-channel {lsp_id} 127.0.0.1:19735 1000000sat")
        server.wait_until_succeeds("bitcoin-cli-regtest getmempoolinfo | grep -q '\"size\": 1,'", timeout=60)
        mine(6)
        server.wait_until_succeeds("ldk-payer list-channels | grep -q '\"is_usable\": true'", timeout=120)

    with subtest("first receive, at the minimum: a zero-conf zero-fee channel"):
        assert outcome(pay(1010102)) == "SUCCEEDED"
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

    with subtest("a buy before the LSP's change confirms: no confirmed coin to splice with"):
        assert outcome(pay(1010102)) == "FAILED"
        wait_log("ldk-server-regtest", "Failed to select confirmed UTXOs: Insufficient funds")
        assert the_channel()["channel_value_sats"] == 2000

    with subtest("a second receive splices in; the LSP locks at once, the client at its own depth"):
        mine(1)
        lsp_wallet_synced()
        payment = pay(1010102)
        wait_log("ldk-server-regtest", "Splicing 2000sats into channel")
        wait_log("ldk-server-regtest", "to our peer upon exchanging tx_signatures")
        wait_log("ldk-client", "Waiting for enough confirmations to send splice_locked")
        mine(6)
        assert outcome(payment) == "SUCCEEDED"
        channel = the_channel()
        assert channel["channel_value_sats"] == 4002, channel
        assert channel["outbound_capacity_msat"] == 2000000, channel
        # The client's max_htlc_value_in_flight, fixed at the open: 100% of 2,000 sat.
        assert channel["counterparty_outbound_htlc_maximum_msat"] == 2000000, channel
        assert len(payments("ldk-client")) == 2

    with subtest("the first channel's in-flight maximum caps every later splice"):
        lsp_wallet_synced()
        assert outcome(pay(2020204)) == "FAILED"
        wait_log("ldk-server-regtest", "back rather than opening a channel beside its channel: AboveHtlcMaximum")
        payment = pay(2020203)
        wait_log("ldk-server-regtest", "Splicing 4000sats into channel")
        mine(6)
        assert outcome(payment) == "SUCCEEDED"
        channel = the_channel()
        assert channel["channel_value_sats"] == 8004, channel
        assert channel["outbound_capacity_msat"] == 4000000, channel
        assert channel["counterparty_outbound_htlc_maximum_msat"] == 2000000, channel
        assert len(payments("ldk-client")) == 3
  '';
}
