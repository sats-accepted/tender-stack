# Spec: specs/architecture.md: Fulcrum on regtest follows the blocks a client mines.
{ module }:
{
  name = "fulcrum-regtest";

  nodes.server =
    { pkgs, ... }:
    {
      imports = [ module ];
      services.tender-stack.fulcrum.regtest.enable = true;
      environment.systemPackages = [
        (pkgs.writers.writePython3Bin "electrum-call" { } (builtins.readFile ./electrum-call.py))
      ];
    };

  testScript =
    { nodes, ... }:
    let
      inherit (nodes.server.services.tender-stack.bitcoind.regtest) rpc;
      bitcoind = nodes.server.services.bitcoind.regtest;
      inherit (nodes.server.services.tender-stack.fulcrum.regtest) port;
      call = "electrum-call 127.0.0.1 ${toString port}";
      cli = "runuser -u ${bitcoind.user} -- ${bitcoind.package}/bin/bitcoin-cli -regtest -datadir=${bitcoind.dataDir} -rpcport=${toString rpc.port} -rpccookiefile=${rpc.cookieFile}";
    in
    ''
      import hashlib
      import json

      def block_hash(header):
          return hashlib.sha256(hashlib.sha256(bytes.fromhex(header)).digest()).digest()[::-1].hex()

      # Genesis is years old, so bitcoind leaves IBD, and Fulcrum serves, only once a block is mined.
      server.wait_for_unit("bitcoind-regtest.service")
      mined = json.loads(server.succeed("${cli} generatetodescriptor 1 'raw(51)'"))
      server.wait_for_open_port(${toString port})

      assert json.loads(server.succeed("${call} server.version '[\"test\", \"1.6\"]'")) == ["Fulcrum 2.1.4", "1.6"]

      tip = json.loads(server.succeed("${call} blockchain.headers.subscribe"))
      assert tip["height"] == 1, tip
      assert block_hash(tip["hex"]) == mined[0], (tip, mined)
      genesis = json.loads(server.succeed("${call} blockchain.block.header '[0]'"))
      assert block_hash(genesis) == "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206", genesis

      # A block mined while Fulcrum serves reaches it too.
      mined = json.loads(server.succeed("${cli} generatetodescriptor 1 'raw(51)'"))

      def follows(_):
          tip = json.loads(server.succeed("${call} blockchain.headers.subscribe"))
          return tip["height"] == 2 and block_hash(tip["hex"]) == mined[0]

      retry(follows)

      # Fulcrum turns on its bitcoind's txindex.
      indexes = json.loads(server.succeed("${cli} getindexinfo"))
      assert "txindex" in indexes, indexes

      # Loopback alone, the Electrum port only.
      pid = server.succeed("systemctl show -P MainPID fulcrum-regtest").strip()
      listeners = server.succeed(f"ss -Hltnp | grep 'pid={pid},' | awk '{{print $4}}'").split()
      assert listeners == ["127.0.0.1:${toString port}"], listeners

      assert server.succeed("systemctl show -P LimitCORE fulcrum-regtest").strip() == "0"
      for d in ["/run", "/dev/shm", "/dev/mqueue", "/dev/hugepages"]:
          if d == "/dev/hugepages" and server.execute(f"nsenter -t {pid} -m test -d {d}")[0] != 0:
              continue
          status, out = server.execute(f"nsenter -t {pid} -m touch {d}/probe 2>&1")
          assert status != 0 and "Read-only file system" in out, (d, out)

      server.succeed("systemd-analyze security --threshold=11 fulcrum-regtest.service")
    '';
}
