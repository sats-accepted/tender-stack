# Spec 05: the LSP's P2P port on a LAN, from either side of the firewall, with the admin API still on loopback alone.
{ module }:
let
  # Test-only: share/rpcauth/rpcauth.py ldk-server-regtest test-only-password
  passwordHMAC = "266fe04e9f20108a8feb5865ffc98f12$3ed5180ede73841c49950caf2af0bc19e890c76efcbba8ae00f93c76e699e2b5";
in
{
  name = "ldk-server-lan";

  nodes = {
    server = {
      imports = [ module ];
      virtualisation.vlans = [
        1
        2
      ];
      services.lsp.ldk-server.regtest = {
        enable = true;
        bindAddress = "0.0.0.0";
        firewall.interfaces = [ "eth1" ];
        rpc = {
          inherit passwordHMAC;
          passwordFile = "/etc/ldk-server-regtest-rpc-password";
        };
        lsps2 = {
          openingFeePpm = 10000;
          minOpeningFeeMsat = 0;
          minPaymentSizeMsat = 1010102;
          maxPaymentSizeMsat = 250000000;
          overProvisioningPpm = 1000000;
        };
      };
      environment.etc."ldk-server-regtest-rpc-password".text = "test-only-password";
    };

    lan = {
      virtualisation.vlans = [ 1 ];
    };

    other = {
      virtualisation.vlans = [ 2 ];
    };
  };

  testScript =
    { nodes, ... }:
    let
      eth2 = (builtins.head nodes.server.networking.interfaces.eth2.ipv4.addresses).address;
      port = toString nodes.server.services.lsp.ldk-server.regtest.port;
    in
    ''
      start_all()
      server.wait_for_unit("ldk-server-regtest.service")
      server.wait_for_open_port(${port})

      with subtest("P2P on every address, the admin API on loopback alone"):
          pid = server.succeed("systemctl show -P MainPID ldk-server-regtest").strip()
          listeners = server.succeed(f"ss -Hltnp | grep 'pid={pid},' | awk '{{print $4}}'").split()
          assert sorted(listeners) == ["0.0.0.0:${port}", "127.0.0.1:13536"], listeners

      with subtest("the named interface reaches P2P"):
          lan.wait_until_succeeds("timeout 5 bash -c 'exec 3<>/dev/tcp/server/${port}'", timeout=60)

      with subtest("another interface reaches the server but not P2P"):
          other.wait_until_succeeds("ping -c 1 -W 5 ${eth2}", timeout=60)
          # Dropped, not refused: timeout's 124.
          status, out = other.execute("timeout 5 bash -c 'exec 3<>/dev/tcp/${eth2}/${port}' 2>&1")
          assert status == 124, (status, out)
    '';
}
