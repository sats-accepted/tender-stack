# Spec: specs/architecture.md: the regtest network driven from a second machine: its export, wallet funding, the payer's channel, a JIT buy from a node of the client's, RGS.
{ module }:
let
  lspId = "032713c3f0458d32aa5eeacb5b86e52e9ff64fc96bad34842598f2f909cd337071";
  payerId = "0223349fbb14f5ae13da1d42d919ef09da385101e2309643cc284757a23aaa5879";
in
{
  name = "regtest";

  nodes = {
    network =
      { nodes, ... }:
      {
        imports = [ module ];
        virtualisation = {
          vlans = [ 1 ];
          memorySize = 3072;
          # electrs' and PostgreSQL's files outgrow the default 1 GiB.
          diskSize = 4096;
        };
        services.tender-stack.regtest = {
          enable = true;
          firewall.interfaces = [ "eth1" ];
          rpcAllowFrom = [ nodes.client.networking.primaryIPAddress ];
        };
      };

    client =
      {
        lib,
        nodes,
        pkgs,
        ...
      }:
      let
        address = nodes.network.networking.primaryIPAddress;
        # The certificates name 127.0.0.1, so the client calls the admin APIs through local forwards.
        forward = port: {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${lib.getExe pkgs.socat} TCP-LISTEN:${toString port},bind=127.0.0.1,fork,reuseaddr TCP:${address}:${toString port}";
        };
      in
      {
        virtualisation = {
          vlans = [ 1 ];
          memorySize = 1536;
        };
        environment.systemPackages = [
          nodes.network.services.tender-stack.ldk-server.regtest.package
          pkgs.bitcoind
          pkgs.curl
          pkgs.jq
        ];
        systemd.services = {
          forward-lsp = forward 13537;
          forward-payer = forward 23537;
          # The client's own node; the test writes its config.
          ldk-client.serviceConfig = {
            Type = "notify";
            ExecStart = "${lib.getExe nodes.network.services.tender-stack.ldk-server.regtest.package} /var/lib/ldk-client/config.toml";
            StateDirectory = "ldk-client";
          };
        };
      };
  };

  testScript =
    { nodes, ... }:
    let
      address = nodes.network.networking.primaryIPAddress;
      # A build with LSPS2 service requires the section of every node.
      section =
        if
          nodes.network.services.tender-stack.ldk-server.regtest.package.tender-stack.lsps2Service or false
        then
          ''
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
          ''
          # The fork's splice keys make this one required.
          + (
            if
              nodes.network.services.tender-stack.ldk-server.regtest.package.tender-stack.lsps2Splice or false
            then
              ''
                existing_client_buys = "open"
              ''
            else
              ""
          )
        else
          "";
    in
    ''
      import json
      import shlex

      start_all()
      network.wait_for_file("/run/regtest/ready", timeout=300)

      with subtest("the export holds each node's credentials and id"):
          for name in ["lsp", "payer"]:
              network.succeed(f"test -s /run/regtest/{name}/tls.crt -a -s /run/regtest/{name}/admin.macaroon")
              client.succeed(f"mkdir -p /root/{name}")
              for f in ["tls.crt", "admin.macaroon"]:
                  content = network.succeed(f"cat /run/regtest/{name}/{f}")
                  client.succeed(f"cat > /root/{name}/{f} << 'EOF'\n{content}\nEOF")
          for name, node_id in [("lsp", "${lspId}"), ("payer", "${payerId}")]:
              assert network.succeed(f"cat /run/regtest/{name}/node-id").strip() == node_id
              assert json.loads(network.succeed(f"cat /run/regtest/{name}/node-info.json"))["node_id"] == node_id
          assert network.succeed("cat /run/regtest/ready").strip().isdigit()

      bc = "bitcoin-cli -regtest -rpcconnect=${address} -rpcport=18443 -rpcuser=harness -rpcpassword=regtest"

      def node(name, port):
          return f"ldk-server-cli -b 127.0.0.1:{port} -t /root/{name}/tls.crt -m $(cat /root/{name}/admin.macaroon)"

      lsp = node("lsp", 13537)
      payer = node("payer", 23537)
      own = "ldk-server-cli -c /var/lib/ldk-client/config.toml"

      def call(cli, args):
          return json.loads(client.succeed(f"{cli} {args}"))

      def mine(n):
          client.succeed(f"{bc} -rpcwallet=harness generatetoaddress {n} $({bc} -rpcwallet=harness getnewaddress)")

      with subtest("a client funds nodes through bitcoind's wallet"):
          client.succeed(f"{bc} createwallet harness")
          mine(101)
          for cli in [lsp, payer]:
              client.succeed(f"{bc} -rpcwallet=harness sendtoaddress {call(cli, 'onchain-receive')['address']} 0.1")
          mine(6)
          for cli in [lsp, payer]:
              client.wait_until_succeeds(f"{cli} get-balances | grep -q '\"spendable_onchain_balance_sats\": [1-9]'", timeout=120)

      with subtest("the payer opens an announced channel to the LSP"):
          client.succeed(f"{payer} open-channel ${lspId} 127.0.0.1:19735 1000000sat --announce-channel")
          client.wait_until_succeeds(f"[ $({bc} getmempoolinfo | jq .size) -ge 1 ]", timeout=60)
          mine(7)
          client.wait_until_succeeds(f"{payer} list-channels | grep -q '\"is_usable\": true'", timeout=120)

      with subtest("a node of the client's buys a JIT channel, paid by the payer"):
          config = """
      [node]
      network = "regtest"
      listening_addresses = ["127.0.0.1:19736"]
      grpc_service_address = "127.0.0.1:13538"
      enable_zero_fee_commitments = true
      anchor_per_channel_reserve_sats = 0
      [storage.disk]
      dir_path = "/var/lib/ldk-client"
      [log]
      level = "Info"
      log_to_file = false
      [bitcoind]
      rpc_address = "${address}:18443"
      rpc_user = "harness"
      rpc_password = "regtest"
      [[liquidity.lsps_client]]
      node_pubkey = "${lspId}"
      address = "${address}:19735"
      trust_peer_0conf = true
      ${section}
      """
          client.succeed(f"mkdir -p /var/lib/ldk-client && cat > /var/lib/ldk-client/config.toml << 'EOF'\n{config}\nEOF")
          client.succeed("systemctl start ldk-client")
          client.wait_until_succeeds("journalctl -u ldk-client -o cat | grep -F 'LSP protocols discovery complete.'", timeout=120)
          invoice = call(own, "bolt11-receive-via-jit-channel 1010102msat")["invoice"]
          payment = call(payer, f"bolt11-send {invoice}")["payment_id"]
          client.wait_until_succeeds(
              f"{payer} list-payments | jq -e '.list[] | select(.payment_id == \"{payment}\" and .status == \"SUCCEEDED\")'", timeout=120
          )
          [channel] = call(own, "list-channels")["channels"]
          assert channel["counterparty_node_id"] == "${lspId}" and channel["is_usable"], channel
          [received] = call(own, "list-payments")["list"]
          # Staging's 1% fee on the payment.
          assert received["kind"]["kind"]["bolt11"]["counterparty_skimmed_fee_msat"] == 10102, received

      with subtest("vss-server-regtest starts with the profile and answers on 18080"):
          network.wait_for_unit("vss-server-regtest.service")
          network.wait_for_open_port(18080, addr="${address}")
          client.succeed("curl -sf http://${address}:18080/metrics > /dev/null")
          status = client.succeed("curl -s -o /dev/null -w '%{http_code}' -X POST http://${address}:18080/vss/getObject")
          assert status == "401", f"unsigned getObject answered {status}"

      with subtest("RGS serves the announced channel after a restart"):
          network.succeed("systemctl restart rgs-regtest")
          network.wait_until_succeeds(
              "journalctl -u rgs-regtest -o cat | grep -q " + shlex.quote("Persisting 18446744073709551615-second snapshot: .* (3 messages, 1 announcements, 2 updates"),
              timeout=120,
          )
          client.wait_until_succeeds("curl -sf -o /dev/null http://${address}:18011/snapshot/v2/0", timeout=60)
    '';
}
