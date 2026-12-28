# Spec: specs/deployment-and-bootstrap.md: each profile's deployment file boots its services on regtest, healthy and on loopback alone.
{ module, upstreamPackage }:
let
  node = configFile: {
    imports = [ module ];
    services.lsp.deployment = { inherit configFile; };
    virtualisation.memorySize = 2048;
  };
  # The default 1 GiB fills under the services and a backup repository.
  backedUp =
    configFile:
    node configFile
    // {
      virtualisation = {
        memorySize = 2048;
        diskSize = 4096;
      };
    };
in
{
  name = "deployment";

  nodes = {
    privateNode = node ./fixtures/deployment-private.toml;
    routingNode = node ./fixtures/deployment-routing.toml;
    walletBackend = backedUp ./fixtures/deployment-wallet.toml;
    fullLsp = backedUp ./fixtures/deployment-full.toml;
  };

  testScript = ''
    import json
    import tomllib

    SYSCTLS = {
        "net/mptcp/enabled": "0",
        "kernel/yama/ptrace_scope": "2",
        "fs/protected_fifos": "2",
        "fs/protected_regular": "2",
        "fs/suid_dumpable": "0",
        "kernel/core_pattern": "|/bin/false",
        "net/ipv4/tcp_rfc1337": "1",
        "dev/tty/ldisc_autoload": "0",
        "kernel/kptr_restrict": "2",
        "kernel/dmesg_restrict": "1",
    }
    BITCOIND = "bitcoind-regtest"
    LDK = "ldk-server-regtest"
    PG = "vss-regtest-postgresql"


    def boot(machine):
        machine.start()
        machine.wait_for_unit("multi-user.target")
        machine.wait_for_unit(f"{BITCOIND}.service")


    def esplora_follows(machine):
        # electrs serves HTTP only once bitcoind has left IBD.
        machine.wait_until_succeeds("bitcoin-cli-regtest generatetodescriptor 1 'raw(51)'")
        machine.wait_for_unit("esplora-regtest.service")
        machine.wait_for_open_port(3002)
        t.assertEqual(machine.succeed("curl -sf http://127.0.0.1:3002/blocks/tip/height"), "1")


    def node_up(machine):
        machine.wait_for_unit(f"{LDK}.service")
        machine.wait_for_open_port(19735)
        machine.wait_until_succeeds("ldk-server-cli-regtest get-node-info")


    def start_script(machine):
        return machine.succeed(f"systemctl show -P ExecStart {LDK}").split("path=")[1].split(" ")[0]


    def node_config(machine):
        path = machine.succeed(f"grep -o '/nix/store/[^ ]*\\.toml' {start_script(machine)}").strip()
        return tomllib.loads(machine.succeed(f"cat {path}"))


    def unit_files(machine):
        listed = machine.succeed("systemctl list-unit-files --no-legend --plain")
        return [line.split()[0] for line in listed.splitlines()]


    def loopback_only(machine):
        listeners = machine.succeed("ss -Htln | awk '{ print $4 }'").split()
        beyond = [a for a in listeners if not a.startswith(("127.", "[::1]:"))]
        t.assertEqual(beyond, [])


    def healthy(machine, units):
        status, out = machine.execute("lsp status --json --check")
        t.assertEqual(status, 0, out)
        # A manifest that lost a service would pass --check too.
        t.assertEqual({u["unit"] for u in json.loads(out)["units"]}, {f"{u}.service" for u in units})


    with subtest("private-node"):
        boot(privateNode)
        live = {k: privateNode.succeed(f"cat /proc/sys/{k}").strip() for k in SYSCTLS}
        t.assertEqual(live, SYSCTLS)
        node_up(privateNode)
        units = unit_files(privateNode)
        t.assertIn(f"{LDK}.service", units)
        t.assertEqual([u for u in units if u.startswith(("esplora", "fulcrum", "rgs", "vss"))], [])
        start = privateNode.succeed(f"cat {start_script(privateNode)}")
        t.assertIn("exec ${upstreamPackage}/bin/ldk-server /nix/store/", start)
        config = node_config(privateNode)
        t.assertNotIn("liquidity", config)
        t.assertNotIn("alias", config["node"])
        t.assertNotIn("rgs_server_url", config["node"])
        loopback_only(privateNode)
        healthy(privateNode, [BITCOIND, LDK])
        privateNode.shutdown()

    with subtest("routing-node"):
        boot(routingNode)
        node_up(routingNode)
        config = node_config(routingNode)
        t.assertEqual(config["node"]["alias"], "routing")
        t.assertEqual(config["node"]["announcement_addresses"], ["203.0.113.10:9735"])
        t.assertNotIn("liquidity", config)
        t.assertNotIn("rgs_server_url", config["node"])
        loopback_only(routingNode)
        healthy(routingNode, [BITCOIND, LDK])
        routingNode.shutdown()

    with subtest("wallet-backend"):
        boot(walletBackend)
        esplora_follows(walletBackend)
        walletBackend.wait_for_unit(f"{PG}.service")
        walletBackend.wait_for_unit("vss-server-regtest.service")
        walletBackend.wait_for_open_port(18080)
        t.assertEqual([u for u in unit_files(walletBackend) if u.startswith("ldk-server")], [])
        # Before lsp status, so the check's own timer cannot be caught mid-failure from boot.
        walletBackend.succeed(f"systemctl start {PG}-backup-check.service")
        loopback_only(walletBackend)
        healthy(walletBackend, [BITCOIND, "esplora-regtest", "vss-server-regtest", PG])
        walletBackend.shutdown()

    with subtest("full-lsp"):
        boot(fullLsp)
        esplora_follows(fullLsp)
        fullLsp.wait_for_unit(f"{PG}.service")
        fullLsp.wait_for_unit("vss-server-regtest.service")
        fullLsp.wait_for_open_port(18080)
        node_up(fullLsp)
        config = node_config(fullLsp)
        t.assertIn("lsps2_service", config["liquidity"])
        t.assertNotIn("rgs_server_url", config["node"])
        fullLsp.succeed(f"systemctl start {PG}-backup-check.service")
        loopback_only(fullLsp)
        healthy(fullLsp, [BITCOIND, "esplora-regtest", "vss-server-regtest", PG, LDK])
        fullLsp.shutdown()
  '';
}
