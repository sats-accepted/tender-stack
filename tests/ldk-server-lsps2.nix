# Spec 05: the LSP's node serves LSPS2 on regtest to an LDK Node client: discovery over LSPS0, then a JIT invoice on its schedule.
{ module, package }:
let
  # Test-only: share/rpcauth/rpcauth.py ldk-server-regtest test-only-password
  password = "test-only-password";
  passwordHMAC = "266fe04e9f20108a8feb5865ffc98f12$3ed5180ede73841c49950caf2af0bc19e890c76efcbba8ae00f93c76e699e2b5";

  # Test-only LDK Server nodes; the test writes each one's config before starting it.
  peers = [ "client" ];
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
    ports = {"client": (29735, 23536)}

    def call(cli, args):
        return json.loads(server.succeed(f"{cli} {args}"))

    def start_peer(name, liquidity):
        p2p, grpc = ports[name]
        user, secret = server.succeed("cat /run/bitcoind-regtest/cookie").strip().split(":", 1)
        config = f"""
    [node]
    network = "regtest"
    listening_addresses = ["127.0.0.1:{p2p}"]
    grpc_service_address = "127.0.0.1:{grpc}"
    enable_zero_fee_commitments = true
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
    """)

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
  '';
}
