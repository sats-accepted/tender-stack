# Spec 02: bitcoind, a mutinynet instance started offline, at its genesis block.
{ module }:
{
  name = "bitcoind";

  nodes.machine = {
    imports = [ module ];
    services.lsp.bitcoind.mutinynet.enable = true;
  };

  testScript =
    { nodes, ... }:
    let
      bitcoind = nodes.machine.services.bitcoind.mutinynet;
      inherit (nodes.machine.services.lsp.bitcoind.mutinynet) rpc;
      cli = "runuser -u ${bitcoind.user} -- ${bitcoind.package}/bin/bitcoin-cli -signet -datadir=${bitcoind.dataDir} -rpcport=${toString rpc.port} -rpccookiefile=${rpc.cookieFile}";
    in
    ''
      import json

      machine.wait_for_unit("bitcoind-mutinynet.service")
      # Active through -startupnotify, once the chain state is loaded.
      assert machine.succeed("systemctl show -P Type bitcoind-mutinynet").strip() == "notify"

      info = json.loads(machine.succeed("${cli} getblockchaininfo"))
      assert info["chain"] == "signet", info
      assert info["blocks"] == 0, info
      # Mutinynet's challenge, on the signet genesis block every signet shares.
      assert info["signet_challenge"] == "512102f7561d208dd9ae99bf497273e16f389bdbd6c4742ddb8e6b216e64fa2928ad8f51ae", info
      assert info["bestblockhash"] == "00000008819873e925422c1ff0f99f7cc9bbb232af63a077a480a3633bee1ef6", info
      machine.succeed("journalctl -u bitcoind-mutinynet | grep -F 'Command-line arg: signetblocktime=\"30\"'")
      # No txindex unless a client asks for one.
      assert json.loads(machine.succeed("${cli} getindexinfo")) == {}

      # The cookie's directory admits rpc.group alone.
      assert machine.succeed("stat -c '%a %U %G' ${dirOf rpc.cookieFile}").split() == ["750", "${bitcoind.user}", "${rpc.group}"]
      machine.succeed("test -s ${rpc.cookieFile}")
      machine.fail("runuser -u nobody -- cat ${rpc.cookieFile}")

      # RPC on loopback alone, and no P2P listener.
      pid = machine.succeed("systemctl show -P MainPID bitcoind-mutinynet").strip()
      listeners = machine.succeed(f"ss -Hltnp | grep 'pid={pid},' | awk '{{print $4}}'").split()
      assert sorted(listeners) == ["127.0.0.1:${toString rpc.port}", "[::1]:${toString rpc.port}"], listeners

      # The host's shared-memory directories are read-only inside the unit.
      for d in ["/dev/shm", "/dev/mqueue"]:
          status, out = machine.execute(f"nsenter -t {pid} -m touch {d}/probe 2>&1")
          assert status != 0 and "Read-only file system" in out, (d, out)

      machine.succeed("systemd-analyze security --threshold=14 bitcoind-mutinynet.service")
    '';
}
