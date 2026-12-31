# Spec: specs/architecture.md: IPv6 listeners across services: loopback, wildcard socket modes, and bitcoind DAD wait.
{ module }:
let
  dummyPeer = "02${builtins.concatStringsSep "" (builtins.genList (_: "0") 64)}@127.0.0.1:19735";

  listenerServices =
    {
      config,
      bindAddress,
      managed,
    }:
    {
      vss-server.regtest = {
        enable = true;
        inherit bindAddress;
        firewall.managed = managed;
      };
      esplora.regtest = {
        enable = true;
        inherit bindAddress;
        firewall.managed = managed;
      };
      fulcrum.regtest = {
        enable = true;
        inherit bindAddress;
        firewall.managed = managed;
      };
      rgs.regtest = {
        enable = true;
        inherit bindAddress;
        firewall.managed = managed;
        peers = [ dummyPeer ];
      };
      ldk-server.regtest = {
        enable = true;
        package = config.services.tender-stack.internal.packages.ldk-server-upstream;
        inherit bindAddress;
        firewall.managed = managed;
      };
    };
in
{
  name = "ipv6-listeners";

  nodes = {
    loopback =
      { config, pkgs, ... }:
      {
        imports = [ module ];
        virtualisation = {
          memorySize = 2048;
          # electrs and two PostgreSQL clusters outgrow the default 1 GiB.
          diskSize = 4096;
        };
        services.tender-stack =
          listenerServices {
            inherit config;
            bindAddress = "::1";
            managed = true;
          }
          // {
            bitcoind.regtest = {
              enable = true;
              rest.enable = true;
              wallet = false;
              rpc = {
                bind = [ "::1" ];
                allowFrom = [ "::1" ];
              };
            };
          };
        environment.systemPackages = [
          pkgs.curl
          pkgs.iproute2
          pkgs.python3
          config.services.bitcoind.regtest.package
        ];
      };

    wildcard =
      { config, pkgs, ... }:
      {
        imports = [ module ];
        virtualisation = {
          memorySize = 2048;
          diskSize = 4096;
        };
        networking.firewall.enable = false;
        services.tender-stack =
          listenerServices {
            inherit config;
            bindAddress = "::";
            managed = false;
          }
          // {
            bitcoind.regtest = {
              enable = true;
              rest.enable = true;
              wallet = false;
              rpc = {
                bind = [ "::" ];
                allowFrom = [ "::/0" ];
              };
            };
          };
        environment.systemPackages = [
          pkgs.curl
          pkgs.iproute2
          pkgs.python3
          config.services.bitcoind.regtest.package
        ];
      };

    dad =
      { lib, pkgs, ... }:
      {
        imports = [ module ];
        services.tender-stack.bitcoind.regtest = {
          enable = true;
          rest.enable = true;
          wallet = false;
          rpc = {
            bind = [ "fd00:dead:beef::1" ];
            allowFrom = [ "fd00:dead:beef::/64" ];
          };
        };
        systemd.services.bitcoind-regtest.wantedBy = lib.mkForce [ ];
        environment.systemPackages = [
          pkgs.curl
          pkgs.iproute2
          pkgs.python3
        ];
      };
  };

  testScript = ''
    import json
    import shlex

    def can_connect(machine, host, port):
        code = (
            "import socket; "
            f"s = socket.create_connection(({host!r}, {port}), timeout=3); "
            "s.close()"
        )
        rc, _ = machine.execute(f"python3 -c {shlex.quote(code)}")
        return rc == 0

    def listeners_for(machine, unit):
        pid = machine.succeed(f"systemctl show -P MainPID {unit}").strip()
        return sorted(machine.succeed(f"ss -Hltnp | grep 'pid={pid},' | awk '{{print $4}}'").split())

    def mine_one(machine):
        machine.succeed(
            "bitcoin-cli -regtest -rpcport=18443 -rpccookiefile=/run/bitcoind-regtest/cookie "
            "generatetodescriptor 1 'raw(51)'"
        )

    start_all()

    with subtest("loopback ::1 listeners across all six services"):
        loopback.wait_for_unit("bitcoind-regtest.service")
        loopback.wait_for_open_port(18443)
        assert listeners_for(loopback, "bitcoind-regtest") == ["127.0.0.1:18443", "[::1]:18443"]
        chain = json.loads(loopback.succeed("curl -gsf http://[::1]:18443/rest/chaininfo.json"))
        assert chain["chain"] == "regtest", chain
        mine_one(loopback)

        loopback.wait_for_unit("vss-server-regtest.service")
        loopback.wait_until_succeeds("curl -gsf http://[::1]:18080/metrics > /dev/null", timeout=60)
        assert listeners_for(loopback, "vss-server-regtest") == ["[::1]:18080"]

        loopback.wait_for_unit("rgs-regtest-http.service")
        loopback.wait_until_succeeds("test \"$(curl -gs -o /dev/null -w '%{http_code}' http://[::1]:18011/)\" = 404", timeout=60)
        assert listeners_for(loopback, "rgs-regtest-http") == ["[::1]:18011"]

        loopback.wait_for_unit("esplora-regtest.service")
        loopback.wait_until_succeeds("curl -gsf http://[::1]:3002/blocks/tip/height | grep -qx 1", timeout=120)
        assert "[::1]:3002" in listeners_for(loopback, "esplora-regtest")

        loopback.wait_for_unit("fulcrum-regtest.service")
        conf = loopback.succeed("grep -oE '/nix/store/[^ ]+fulcrum-regtest\\.conf' /etc/systemd/system/fulcrum-regtest.service | head -1").strip()
        loopback.succeed(f"grep -qx 'tcp = ::1:60401' {conf}")
        fulcrum_probe = (
            "import socket; "
            "s = socket.create_connection(('::1', 60401), timeout=5); "
            "s.sendall(b'{\"id\":1,\"method\":\"server.version\",\"params\":[\"probe\",\"1.6\"]}\\n'); "
            "data = s.recv(4096).decode(); "
            "s.close(); "
            "assert 'Fulcrum' in data, data"
        )
        loopback.wait_until_succeeds(f"python3 -c {shlex.quote(fulcrum_probe)}", timeout=120)
        assert listeners_for(loopback, "fulcrum-regtest") == ["[::1]:60401"]

        loopback.wait_for_unit("ldk-server-regtest.service")
        loopback.wait_until_succeeds(
            "python3 -c \"import socket; s = socket.create_connection(('::1', 19735), timeout=5); s.close()\"",
            timeout=120,
        )
        assert "[::1]:19735" in listeners_for(loopback, "ldk-server-regtest")

    with subtest("wildcard :: socket mode inspection across all six services"):
        wildcard.wait_for_unit("bitcoind-regtest.service")
        wildcard.wait_for_open_port(18443)
        mine_one(wildcard)
        for unit in [
            "vss-server-regtest.service",
            "rgs-regtest-http.service",
            "esplora-regtest.service",
            "fulcrum-regtest.service",
            "ldk-server-regtest.service",
        ]:
            wildcard.wait_for_unit(unit)

        wildcard.wait_until_succeeds("curl -gsf http://[::1]:18080/metrics > /dev/null", timeout=60)
        wildcard.wait_until_succeeds("test \"$(curl -gs -o /dev/null -w '%{http_code}' http://[::1]:18011/)\" = 404", timeout=60)
        wildcard.wait_until_succeeds("curl -gsf http://[::1]:3002/blocks/tip/height | grep -qx 1", timeout=120)
        wildcard.wait_until_succeeds(
            "python3 -c \"import socket; s = socket.create_connection(('::1', 60401), timeout=5); s.close()\"",
            timeout=120,
        )
        wildcard.wait_until_succeeds(
            "python3 -c \"import socket; s = socket.create_connection(('::1', 19735), timeout=5); s.close()\"",
            timeout=120,
        )

        observed = {}
        for unit, port in [
            ("bitcoind-regtest", 18443),
            ("vss-server-regtest", 18080),
            ("rgs-regtest-http", 18011),
            ("esplora-regtest", 3002),
            ("fulcrum-regtest", 60401),
            ("ldk-server-regtest", 19735),
        ]:
            ls = listeners_for(wildcard, unit)
            v6_ok = can_connect(wildcard, "::1", port)
            v4_ok = can_connect(wildcard, "127.0.0.1", port)
            observed[unit] = {"listeners": ls, "v6": v6_ok, "v4": v4_ok}
            assert v6_ok, (unit, port, observed[unit])

        assert observed["bitcoind-regtest"]["listeners"] == ["127.0.0.1:18443", "[::]:18443"], observed["bitcoind-regtest"]
        assert observed["bitcoind-regtest"]["v4"] is True
        assert observed["vss-server-regtest"]["listeners"] == ["*:18080"], observed["vss-server-regtest"]
        assert observed["vss-server-regtest"]["v4"] is True
        assert observed["rgs-regtest-http"]["listeners"] == ["[::]:18011"], observed["rgs-regtest-http"]
        assert observed["rgs-regtest-http"]["v4"] is False
        assert "*:3002" in observed["esplora-regtest"]["listeners"], observed["esplora-regtest"]
        assert observed["esplora-regtest"]["v4"] is True
        assert observed["fulcrum-regtest"]["listeners"] == ["[::]:60401"], observed["fulcrum-regtest"]
        assert observed["fulcrum-regtest"]["v4"] is False
        assert "*:19735" in observed["ldk-server-regtest"]["listeners"], observed["ldk-server-regtest"]
        assert observed["ldk-server-regtest"]["v4"] is True

    with subtest("bitcoind waits for tentative IPv6 address to clear DAD"):
        dad.succeed("ip link add veth0 type veth peer name veth1")
        dad.succeed("sysctl -w net.ipv6.conf.veth0.accept_dad=1 net.ipv6.conf.veth0.dad_transmits=4 net.ipv6.neigh.veth0.retrans_time_ms=1000")
        dad.succeed("ip link set veth0 up && ip link set veth1 up")
        link_local_probe = (
            "import errno, socket; "
            "s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM); "
            "err = None\n"
            "try:\n"
            "    s.bind(('fe80::1', 0))\n"
            "except OSError as e:\n"
            "    err = e.errno\n"
            "finally:\n"
            "    s.close()\n"
            "assert err == errno.EINVAL, f'expected EINVAL, got {err}'"
        )
        dad.succeed(f"python3 -c {shlex.quote(link_local_probe)}")
        dad.succeed("ip -6 addr add fd00:dead:beef::1/64 dev veth0")
        dad.succeed("ip -o addr show to fd00:dead:beef::1 | grep -q tentative")
        assert dad.succeed("ip -o addr show to fd00:dead:beef::1 -tentative -dadfailed").strip() == ""
        tentative_probe = (
            "import errno, socket; "
            "s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM); "
            "err = None\n"
            "try:\n"
            "    s.bind(('fd00:dead:beef::1', 0))\n"
            "except OSError as e:\n"
            "    err = e.errno\n"
            "finally:\n"
            "    s.close()\n"
            "assert err == errno.EADDRNOTAVAIL, f'expected EADDRNOTAVAIL, got {err}'"
        )
        dad.succeed(f"python3 -c {shlex.quote(tentative_probe)}")
        dad.succeed("systemctl start bitcoind-regtest.service")
        assert dad.succeed("ip -o addr show to fd00:dead:beef::1 -tentative -dadfailed").strip() != ""
        assert listeners_for(dad, "bitcoind-regtest") == [
            "127.0.0.1:18443",
            "[::1]:18443",
            "[fd00:dead:beef::1]:18443",
        ]
        chain = json.loads(dad.succeed("curl -gsf http://[fd00:dead:beef::1]:18443/rest/chaininfo.json"))
        assert chain["chain"] == "regtest", chain

    with subtest("bitcoind fails after 60 s on dadfailed IPv6 address"):
        dad.succeed("systemctl stop bitcoind-regtest.service")
        dad.succeed("ip -6 addr del fd00:dead:beef::1/64 dev veth0")
        dad.succeed("ip netns add dup")
        dad.succeed("ip link set veth1 netns dup")
        dad.succeed("ip netns exec dup ip link set veth1 up")
        dad.succeed("ip netns exec dup ip -6 addr add fd00:dead:beef::1/64 dev veth1 nodad")
        dad.succeed("sysctl -w net.ipv6.conf.veth0.accept_dad=1 net.ipv6.conf.veth0.dad_transmits=1")
        dad.succeed("ip -6 addr add fd00:dead:beef::1/64 dev veth0")
        dad.wait_until_succeeds("ip -o addr show to fd00:dead:beef::1 | grep -q dadfailed", timeout=30)
        assert dad.succeed("ip -o addr show to fd00:dead:beef::1 -tentative -dadfailed").strip() == ""
        cursor = dad.succeed("journalctl --show-cursor -n 0 | sed -n 's/^-- cursor: //p'").strip()
        dad.fail("systemctl start bitcoind-regtest.service")
        dad.succeed(
            f"journalctl -u bitcoind-regtest --after-cursor={shlex.quote(cursor)} -o cat | "
            "grep -qF 'fd00:dead:beef::1 is still tentative or dadfailed after 60 s; not starting without it'"
        )
  '';
}
