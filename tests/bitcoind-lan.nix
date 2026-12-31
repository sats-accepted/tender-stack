# Spec: specs/architecture.md: bitcoind, mainnet's RPC and REST bound to a LAN address, reached from an allowed host and refused to another; regtest's bound to 0.0.0.0.
{ module }:
let
  # Test-only: share/rpcauth/rpcauth.py probe test-only-password
  password = "test-only-password";
in
{
  name = "bitcoind-lan";

  nodes = {
    server =
      { config, nodes, ... }:
      {
        imports = [ module ];
        services.tender-stack.bitcoind.mainnet = {
          enable = true;
          rest.enable = true;
          rpc = {
            users.probe = {
              passwordHMAC = "266fe04e9f20108a8feb5865ffc98f12$3ed5180ede73841c49950caf2af0bc19e890c76efcbba8ae00f93c76e699e2b5";
              calls = [ "getblockcount" ];
            };
            bind = [ config.networking.primaryIPAddress ];
            allowFrom = [ nodes.client.networking.primaryIPAddress ];
          };
        };
        # The host's part: its firewall admits the port, so only Core's allow list refuses the stranger.
        networking.firewall.allowedTCPPorts = [ config.services.tender-stack.bitcoind.mainnet.rpc.port ];
      };

    # Lists its own LAN address beside 0.0.0.0.
    wildcard =
      {
        config,
        nodes,
        pkgs,
        ...
      }:
      {
        imports = [ module ];
        services.tender-stack.bitcoind.regtest = {
          enable = true;
          rpc = {
            users.probe = {
              passwordHMAC = "266fe04e9f20108a8feb5865ffc98f12$3ed5180ede73841c49950caf2af0bc19e890c76efcbba8ae00f93c76e699e2b5";
              calls = [ "getblockcount" ];
            };
            bind = [
              "0.0.0.0"
              config.networking.primaryIPAddress
            ];
            allowFrom = [ nodes.client.networking.primaryIPAddress ];
          };
        };
        networking.firewall.allowedTCPPorts = [ config.services.tender-stack.bitcoind.regtest.rpc.port ];
        environment.systemPackages = [ pkgs.curl ];
      };

    p2p =
      { config, ... }:
      {
        imports = [ module ];
        services.tender-stack.bitcoind.regtest = {
          enable = true;
          dbCache = 64;
          prune = 550;
          p2p = {
            listen = true;
            bind = [ config.networking.primaryIPAddress ];
            firewall.interfaces = [ "eth1" ];
          };
        };
      };

    client =
      { pkgs, ... }:
      {
        environment.systemPackages = [ pkgs.curl ];
      };

    stranger =
      { pkgs, ... }:
      {
        environment.systemPackages = [
          pkgs.curl
          pkgs.netcat
        ];
      };
  };

  testScript =
    { nodes, ... }:
    let
      inherit (nodes.server.services.tender-stack.bitcoind.mainnet.rpc) port;
      eth1 = builtins.head nodes.server.networking.interfaces.eth1.ipv4.addresses;
      url = "http://${eth1.address}:${toString port}";
      regtestPort = nodes.wildcard.services.tender-stack.bitcoind.regtest.rpc.port;
      regtestUrl = "http://${nodes.wildcard.networking.primaryIPAddress}:${toString regtestPort}";
      p2pEth1 = builtins.head nodes.p2p.networking.interfaces.eth1.ipv4.addresses;
      p2pPort = nodes.p2p.services.tender-stack.bitcoind.regtest.p2p.port;
      p2pRpcPort = nodes.p2p.services.tender-stack.bitcoind.regtest.rpc.port;
    in
    ''
      import json

      call = """curl -sf --user probe:${password} --data-binary '{"jsonrpc": "2.0", "id": 0, "method": "getblockcount"}' ${url}/"""
      rest = "curl -sf ${url}/rest/chaininfo.json"
      regtestCall = """curl -sf --user probe:${password} --data-binary '{"jsonrpc": "2.0", "id": 0, "method": "getblockcount"}' ${regtestUrl}/"""

      start_all()
      server.wait_for_unit("bitcoind-mainnet.service")

      # Loopback and the bound address alone.
      pid = server.succeed("systemctl show -P MainPID bitcoind-mainnet").strip()
      listeners = server.succeed(f"ss -Hltnp | grep 'pid={pid},' | awk '{{print $4}}'").split()
      assert sorted(listeners) == sorted(["127.0.0.1:${toString port}", "[::1]:${toString port}", "${eth1.address}:${toString port}"]), listeners

      # The allowed host reaches RPC and REST.
      assert json.loads(client.succeed(call))["result"] == 0
      assert json.loads(client.succeed(rest))["chain"] == "main"

      # The stranger reaches the port, and Core closes the connection without an HTTP reply.
      stranger.succeed("nc -z -w 5 ${eth1.address} ${toString port}")
      for probe in (call, rest):
          status, code = stranger.execute(probe + " -o /dev/null -w '%{http_code}'")
          # 52 if the close reaches curl as an empty reply, 56 if as a reset; an HTTP error would be 22.
          assert status in (52, 56) and code == "000", (status, code)

      # Without the address, the start fails after the wait, and the retry succeeds once it is back.
      server.succeed("systemctl stop bitcoind-mainnet")
      server.succeed("ip addr del ${eth1.address}/${toString eth1.prefixLength} dev eth1")
      server.fail("systemctl start bitcoind-mainnet")
      server.succeed("journalctl -u bitcoind-mainnet -o cat | grep -F 'no interface has ${eth1.address} after 60 s'")
      server.succeed("ip addr add ${eth1.address}/${toString eth1.prefixLength} dev eth1")
      client.wait_until_succeeds(call, timeout=120)

      # 0.0.0.0 beside ::1, nothing waited for, reached over the LAN and on loopback.
      wildcard.wait_for_unit("bitcoind-regtest.service")
      pid = wildcard.succeed("systemctl show -P MainPID bitcoind-regtest").strip()
      listeners = wildcard.succeed(f"ss -Hltnp | grep 'pid={pid},' | awk '{{print $4}}'").split()
      assert sorted(listeners) == sorted(["0.0.0.0:${toString regtestPort}", "[::1]:${toString regtestPort}"]), listeners
      assert json.loads(client.succeed(regtestCall))["result"] == 0
      assert json.loads(wildcard.succeed(regtestCall.replace("${regtestUrl}", "http://127.0.0.1:${toString regtestPort}")))["result"] == 0

      p2p.wait_for_unit("bitcoind-regtest.service")
      p2p_journal = p2p.succeed("journalctl -u bitcoind-regtest -o cat")
      assert 'Command-line arg: dbcache="64"' in p2p_journal, p2p_journal
      assert 'Command-line arg: prune="550"' in p2p_journal, p2p_journal
      pid = p2p.succeed("systemctl show -P MainPID bitcoind-regtest").strip()
      listeners = p2p.succeed(f"ss -Hltnp | grep 'pid={pid},' | awk '{{print $4}}'").split()
      assert sorted(listeners) == sorted([
          "127.0.0.1:${toString p2pRpcPort}",
          "[::1]:${toString p2pRpcPort}",
          "${p2pEth1.address}:${toString p2pPort}",
      ]), listeners
      stranger.succeed("nc -z -w 5 ${p2pEth1.address} ${toString p2pPort}")
      p2p.succeed("systemctl stop bitcoind-regtest")
      p2p.succeed("ip addr del ${p2pEth1.address}/${toString p2pEth1.prefixLength} dev eth1")
      p2p.fail("systemctl start bitcoind-regtest")
      p2p.succeed("journalctl -u bitcoind-regtest -o cat | grep -F 'no interface has ${p2pEth1.address} after 60 s'")
      p2p.succeed("ip addr add ${p2pEth1.address}/${toString p2pEth1.prefixLength} dev eth1")
      stranger.wait_until_succeeds("nc -z -w 5 ${p2pEth1.address} ${toString p2pPort}", timeout=120)
    '';
}
