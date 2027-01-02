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
      services.tender-stack.rgs.regtest = {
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

    lateBind =
      { pkgs, ... }:
      {
        imports = [ module ];
        virtualisation.vlans = [ ];
        services.tender-stack.rgs.regtest = {
          enable = true;
          peers = [ "020000000000000000000000000000000000000000000000000000000000000000@127.0.0.1:9735" ];
          bitcoind.remote = {
            address = "127.0.0.1";
            port = 18443;
          };
          http.enable = true;
          bindAddress = "192.0.2.20";
          firewall.managed = false;
        };
        systemd.services.rgs-regtest.enable = false;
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

      with subtest("rgs-http recovers when its non-loopback address appears after boot"):
          lateBind.wait_for_unit("multi-user.target")
          lateBind.wait_until_succeeds(
              "[ \"$(systemctl show -P SubState rgs-regtest-http.service)\" = auto-restart ]",
              timeout=30,
          )
          state = lateBind.succeed(
              "systemctl show -P ActiveState -P SubState rgs-regtest-http.service"
          ).splitlines()
          assert state == ["activating", "auto-restart"], state
          journal = lateBind.succeed("journalctl -u rgs-regtest-http.service --no-pager")
          assert "Cannot assign requested address" in journal, journal

          lateBind.succeed(
              "ip link add dummy0 type dummy"
              " && ip addr add 192.0.2.20/24 dev dummy0"
              " && ip link set dummy0 up"
          )
          lateBind.wait_until_succeeds("systemctl is-active rgs-regtest-http.service", timeout=60)
          lateBind.wait_for_open_port(18011, addr="192.0.2.20")
          recovered = lateBind.succeed(
              "systemctl show -P ActiveState -P SubState -P NRestarts rgs-regtest-http.service"
          ).splitlines()
          assert recovered[0] == "active" and recovered[1] == "running" and int(recovered[2]) >= 1, recovered
          code = lateBind.succeed("curl -s -o /dev/null -w '%{http_code}' http://192.0.2.20:18011/")
          assert code == "404", code
    '';
}
