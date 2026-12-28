# Spec: specs/architecture.md: RGS's snapshots served on a LAN, from either side of the firewall.
{ module }:
{
  name = "rgs-lan";

  nodes = {
    server = {
      imports = [ module ];
      virtualisation.vlans = [
        1
        2
      ];
      services.lsp.rgs.regtest = {
        enable = true;
        # The test writes the snapshot itself.
        peers = [ "020000000000000000000000000000000000000000000000000000000000000000@127.0.0.1:9735" ];
        bindAddress = "0.0.0.0";
        firewall.interfaces = [ "eth1" ];
      };
      # Its rotation would race the test's own snapshot.
      systemd.services.rgs-regtest.enable = false;
    };

    lan =
      { pkgs, ... }:
      {
        virtualisation.vlans = [ 1 ];
        environment.systemPackages = [ pkgs.curl ];
      };

    other =
      { pkgs, ... }:
      {
        virtualisation.vlans = [ 2 ];
        environment.systemPackages = [ pkgs.curl ];
      };
  };

  testScript =
    { nodes, ... }:
    let
      eth2 = (builtins.head nodes.server.networking.interfaces.eth2.ipv4.addresses).address;
    in
    ''
      start_all()
      server.wait_for_open_port(18011)

      # A snapshot as RGS leaves one: a link into snapshots, readable by its group alone.
      server.succeed(
        "install -d -o rgs-regtest -g rgs-regtest -m 0750 /var/lib/rgs-regtest"
        " && cd /var/lib/rgs-regtest"
        " && install -d -o rgs-regtest -g rgs-regtest -m 0750 snapshots/v2 symlinks/v2"
        " && printf 'LDK\\002' > snapshots/v2/full"
        " && chown rgs-regtest:rgs-regtest snapshots/v2/full && chmod 0640 snapshots/v2/full"
        " && ln -s ../../snapshots/v2/full symlinks/v2/0.bin"
      )

      lan.wait_for_unit("multi-user.target")
      lan.succeed("curl -sSf http://server:18011/snapshot/v2/0 | grep -q LDK")

      # eth2 reaches the server but not the port: the firewall drops, so the connection times out.
      other.succeed("ping -c 1 -W 5 ${eth2}")
      status, _ = other.execute("curl -sS --connect-timeout 5 http://${eth2}:18011/snapshot/v2/0")
      assert status == 28, f"curl exited {status}"
    '';
}
