# Spec 09: a hardened host running the full LSP profile on regtest, with backups.
{ module }:
{
  name = "profiles";

  nodes.server =
    { config, pkgs, ... }:
    let
      inherit (config.services.lsp.bitcoind.regtest) rpc;
    in
    {
      imports = [ module ];
      services.lsp.profiles = {
        hardenedHost.enable = true;
        fullLsp = {
          enable = true;
          network = "regtest";
          backupDir = "/var/backup";
          lsps2 = {
            openingFeePpm = 10000;
            minOpeningFeeMsat = 0;
            minPaymentSizeMsat = 1010102;
            maxPaymentSizeMsat = 250000000;
            overProvisioningPpm = 1000000;
          };
        };
      };
      virtualisation.memorySize = 2048;
      # The default 1 GiB fills under four services and a backup repository.
      virtualisation.diskSize = 4096;
      environment.systemPackages = [
        (pkgs.writeShellScriptBin "bitcoin-cli-regtest" ''
          exec ${config.services.bitcoind.regtest.package}/bin/bitcoin-cli -regtest -rpcport=${toString rpc.port} -rpccookiefile=${rpc.cookieFile} "$@"
        '')
      ];
    };

  testScript = ''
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

    start_all()
    server.wait_for_unit("multi-user.target")

    with subtest("the sysctls are live"):
        live = {k: server.succeed(f"cat /proc/sys/{k}").strip() for k in SYSCTLS}
        t.assertEqual(live, SYSCTLS)

    with subtest("the services run"):
        server.wait_for_unit("bitcoind-regtest.service")
        # electrs serves HTTP only once bitcoind has left IBD.
        server.wait_until_succeeds("bitcoin-cli-regtest generatetodescriptor 1 'raw(51)'")
        server.wait_for_open_port(3002)
        t.assertEqual(server.succeed("curl -sf http://127.0.0.1:3002/blocks/tip/height"), "1")
        for unit in ["esplora-regtest", "vss-server-regtest", "ldk-server-regtest"]:
            server.wait_for_unit(f"{unit}.service")
        for port in [18443, 18080, 19735]:
            server.wait_for_open_port(port)

    with subtest("nothing listens beyond loopback"):
        listeners = server.succeed("ss -Htln | awk '{ print $4 }'").split()
        beyond = [a for a in listeners if not a.startswith(("127.", "[::1]:"))]
        t.assertEqual(beyond, [])

    with subtest("the backup check passes"):
        server.wait_for_unit("vss-regtest-postgresql.service")
        server.succeed("systemctl start vss-regtest-postgresql-backup-check.service")
        server.succeed("test -d /var/backup/vss-regtest-postgresql/backup/vss-regtest-postgresql")
  '';
}
