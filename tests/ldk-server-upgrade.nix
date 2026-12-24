# Spec 05: the LSP's node moves from the previous build to the package on its state directory, keeping its channels, balances and routing.
{
  module,
  previous,
  package,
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
    let
      bitcoind = config.services.bitcoind.regtest;
      inherit (config.services.lsp.bitcoind.regtest) rpc;
    in
    {
      imports = [ module ];
      services.lsp.ldk-server.regtest = {
        enable = true;
        package = previous;
        rpc.passwordFile = "/etc/ldk-server-regtest-rpc-password";
        # Spec 05's schedule.
        lsps2 = {
          openingFeePpm = 10000;
          minOpeningFeeMsat = 0;
          minPaymentSizeMsat = 1010102;
          maxPaymentSizeMsat = 250000000;
          overProvisioningPpm = 1000000;
        };
      };
      specialisation.upgraded.configuration.services.lsp.ldk-server.regtest.package = lib.mkForce package;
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
        (pkgs.writeShellScriptBin "bitcoin-cli-regtest" ''
          exec ${bitcoind.package}/bin/bitcoin-cli -regtest -rpcport=${toString rpc.port} -rpccookiefile=${rpc.cookieFile} "$@"
        '')
      ]
      ++ map (
        p:
        pkgs.writeShellScriptBin "ldk-${p}" ''
          exec ${previous}/bin/ldk-server-cli --config /var/lib/ldk-${p}/config.toml "$@"
        ''
      ) peers;
    };

  testScript = ''
    import json

    lsp = "ldk-server-cli-regtest"
    unit = "ldk-server-regtest"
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

    def payments(cli):
        return call(cli, "list-payments").get("list", [])

    def outcome(payment):
        server.wait_until_succeeds(
            f"ldk-payer list-payments | grep -A20 '\"payment_id\": \"{payment}\"' | grep -q -E 'SUCCEEDED|FAILED'", timeout=120
        )
        return next(p for p in payments("ldk-payer") if p["payment_id"] == payment)["status"]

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

    server.wait_for_unit(f"{unit}.service")
    old_pid, exe = daemon()
    assert exe == "${previous}/bin/ldk-server", exe
    mine(101)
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
        before = state()
        assert len(before["channels"]) == 2, before
        print(f"before: {before}")

    with subtest("on the package, the same state directory keeps the channels and balances"):
        server.succeed("/run/current-system/specialisation/upgraded/bin/switch-to-configuration test")
        server.wait_for_unit(f"{unit}.service")
        pid, exe = daemon()
        assert pid != old_pid and exe == "${package}/bin/ldk-server", (old_pid, pid, exe)
        server.succeed(f"journalctl -u {unit} -o cat | grep -F 'Starting ldk-server version 0.1.0 (${package.src.rev})'")
        assert call(lsp, "get-node-info")["node_id"] == lsp_id
        retry(lambda _: all(c["is_usable"] for c in channels(lsp)), timeout_seconds=120)
        synced(lsp)
        after = state()
        print(f"after: {after}")
        assert after == before, (before, after)

    with subtest("on the package, a payment still routes to the client"):
        retry(lambda _: [c["is_usable"] for c in channels("ldk-client")] == [True], timeout_seconds=120)
        retry(lambda _: [c["is_usable"] for c in channels("ldk-payer")] == [True], timeout_seconds=120)
        invoice = call("ldk-client", "bolt11-receive -d upgrade 1000000msat")["invoice"]
        assert outcome(call("ldk-payer", f"bolt11-send {invoice}")["payment_id"]) == "SUCCEEDED"
        retry(lambda _: [c["outbound_capacity_msat"] for c in channels("ldk-client")] == [20800000], timeout_seconds=60)
  '';
}
