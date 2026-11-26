# Spec 02: bitcoind, a mainnet and a mutinynet instance on one host, started offline at their genesis blocks.
{ module }:
let
  # What each network's getblockchaininfo reports at genesis.
  networks = {
    mainnet = {
      flag = "";
      chain = "main";
      genesis = "000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f";
    };
    # The signet genesis block every signet shares.
    mutinynet = {
      flag = "-signet";
      chain = "signet";
      genesis = "00000008819873e925422c1ff0f99f7cc9bbb232af63a077a480a3633bee1ef6";
    };
  };
in
{
  name = "bitcoind";

  nodes.machine = {
    imports = [ module ];
    services.lsp.bitcoind = builtins.mapAttrs (_: _: { enable = true; }) networks;
    virtualisation.memorySize = 2048;
  };

  testScript =
    { nodes, ... }:
    let
      instances = builtins.mapAttrs (
        name: network:
        let
          bitcoind = nodes.machine.services.bitcoind.${name};
          inherit (nodes.machine.services.lsp.bitcoind.${name}) rpc;
        in
        network
        // {
          inherit (bitcoind) user;
          inherit (rpc) cookieFile group port;
          cookieDir = dirOf rpc.cookieFile;
          cli = "runuser -u ${bitcoind.user} -- ${bitcoind.package}/bin/bitcoin-cli ${network.flag} -datadir=${bitcoind.dataDir} -rpcport=${toString rpc.port} -rpccookiefile=${rpc.cookieFile}";
        }
      ) networks;
    in
    ''
      import json

      instances = json.loads('${builtins.toJSON instances}')

      for name, n in instances.items():
          unit = f"bitcoind-{name}"
          machine.wait_for_unit(f"{unit}.service")
          # Active through -startupnotify, once the chain state is loaded.
          assert machine.succeed(f"systemctl show -P Type {unit}").strip() == "notify"

          info = json.loads(machine.succeed(f"{n['cli']} getblockchaininfo"))
          assert info["chain"] == n["chain"], info
          assert info["blocks"] == 0, info
          assert info["bestblockhash"] == n["genesis"], info
          # No txindex unless a client asks for one.
          assert json.loads(machine.succeed(f"{n['cli']} getindexinfo")) == {}
          # Built without a wallet.
          status, out = machine.execute(f"{n['cli']} createwallet probe 2>&1")
          assert status != 0 and "Method not found" in out, (name, out)

          # The cookie's directory admits rpc.group alone.
          assert machine.succeed(f"stat -c '%a %U %G' {n['cookieDir']}").split() == ["750", n["user"], n["group"]]
          machine.succeed(f"test -s {n['cookieFile']}")
          machine.fail(f"runuser -u nobody -- cat {n['cookieFile']}")

          # RPC on loopback alone, and no P2P listener.
          pid = machine.succeed(f"systemctl show -P MainPID {unit}").strip()
          listeners = machine.succeed(f"ss -Hltnp | grep 'pid={pid},' | awk '{{print $4}}'").split()
          assert sorted(listeners) == [f"127.0.0.1:{n['port']}", f"[::1]:{n['port']}"], (name, listeners)

          # The host's shared-memory directories are read-only inside the unit.
          for d in ["/dev/shm", "/dev/mqueue"]:
              status, out = machine.execute(f"nsenter -t {pid} -m touch {d}/probe 2>&1")
              assert status != 0 and "Read-only file system" in out, (name, d, out)

          machine.succeed(f"systemd-analyze security --threshold=14 {unit}.service")

      info = json.loads(machine.succeed(f"{instances['mutinynet']['cli']} getblockchaininfo"))
      assert info["signet_challenge"] == "512102f7561d208dd9ae99bf497273e16f389bdbd6c4742ddb8e6b216e64fa2928ad8f51ae", info
      machine.succeed("journalctl -u bitcoind-mutinynet | grep -F 'Command-line arg: signetblocktime=\"30\"'")
    '';
}
