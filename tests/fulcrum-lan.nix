# Spec: specs/architecture.md: Fulcrum on a LAN over an offline mutinynet bitcoind, queried from either side of its firewall.
{ module }:
{
  name = "fulcrum-lan";

  nodes = {
    server = {
      imports = [ module ];
      virtualisation.vlans = [
        1
        2
      ];
      # Above 2 GiB, a readable /proc/meminfo would size the cache past its floor.
      virtualisation.memorySize = 3072;
      services.tender-stack.fulcrum.mutinynet = {
        enable = true;
        bindAddress = "0.0.0.0";
        firewall.interfaces = [ "eth1" ];
      };
      # Offline at genesis, bitcoind stays in IBD and Fulcrum never serves; a tip of any age counts as recent.
      services.bitcoind.mutinynet.extraCmdlineOptions = [ "-maxtipage=2147483647" ];
    };

    lan =
      { pkgs, ... }:
      {
        virtualisation.vlans = [ 1 ];
        environment.systemPackages = [
          (pkgs.writers.writePython3Bin "electrum-call" { } (builtins.readFile ./electrum-call.py))
        ];
      };

    other =
      { pkgs, ... }:
      {
        virtualisation.vlans = [ 2 ];
        environment.systemPackages = [ pkgs.netcat ];
      };
  };

  testScript =
    { nodes, ... }:
    let
      inherit (nodes.server.services.tender-stack.bitcoind.mutinynet) rpc;
      bitcoind = nodes.server.services.bitcoind.mutinynet;
      inherit (nodes.server.services.tender-stack.fulcrum.mutinynet) port;
      call = "electrum-call ${nodes.server.networking.primaryIPAddress} ${toString port}";
      eth2 = (builtins.head nodes.server.networking.interfaces.eth2.ipv4.addresses).address;
      cli = "runuser -u ${bitcoind.user} -- ${bitcoind.package}/bin/bitcoin-cli -signet -datadir=${bitcoind.dataDir} -rpcport=${toString rpc.port} -rpccookiefile=${rpc.cookieFile}";
    in
    ''
      import hashlib
      import json

      start_all()
      server.wait_for_open_port(${toString port})

      assert json.loads(lan.succeed("${call} server.version '[\"test\", \"1.6\"]'")) == ["Fulcrum 2.1.4", "1.6"]

      # Height 0, and the header Fulcrum indexed hashes to the signet genesis block.
      tip = json.loads(lan.succeed("${call} blockchain.headers.subscribe"))
      assert tip["height"] == 0, tip
      header_hash = hashlib.sha256(hashlib.sha256(bytes.fromhex(tip["hex"])).digest()).digest()[::-1].hex()
      assert header_hash == "00000008819873e925422c1ff0f99f7cc9bbb232af63a077a480a3633bee1ef6", header_hash

      # Without dbMem, Fulcrum cannot read the RAM size and takes its floor.
      server.succeed("journalctl -u fulcrum-mutinynet | grep -q 'DB memory: 512.00 MiB'")

      # Fulcrum turns on its bitcoind's txindex.
      indexes = json.loads(server.succeed("${cli} getindexinfo"))
      assert "txindex" in indexes, indexes

      # A broadcast reaches bitcoind, which rejects the bytes; again after a
      # restart, through the new cookie Fulcrum reads on reconnecting.
      def broadcast_reaches_bitcoind(_):
          _, err = lan.execute("${call} blockchain.transaction.broadcast '[\"00\"]' 2>&1 >/dev/null")
          return "TX decode failed" in err

      assert broadcast_reaches_bitcoind(None)
      server.succeed("systemctl restart bitcoind-mutinynet")
      retry(broadcast_reaches_bitcoind)

      # Only Fulcrum's Electrum port, on every address, and no admin or stats listener.
      pid = server.succeed("systemctl show -P MainPID fulcrum-mutinynet").strip()
      listeners = server.succeed(f"ss -Hltnp | grep 'pid={pid},' | awk '{{print $4}}'").split()
      assert listeners == ["0.0.0.0:${toString port}"], listeners

      # The host's shared-memory directories are read-only inside the unit.
      for d in ["/dev/shm", "/dev/mqueue"]:
          status, out = server.execute(f"nsenter -t {pid} -m touch {d}/probe 2>&1")
          assert status != 0 and "Read-only file system" in out, (d, out)

      # eth2 reaches the server but not the port.
      other.succeed("ping -c 1 -W 5 ${eth2}")
      other.fail("nc -z -w 5 ${eth2} ${toString port}")

      server.succeed("systemd-analyze security --threshold=11 fulcrum-mutinynet.service")
    '';
}
