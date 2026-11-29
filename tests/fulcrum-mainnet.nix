# Spec 03: Fulcrum on mainnet over an offline bitcoind, on loopback by default.
{ module }:
{
  name = "fulcrum-mainnet";

  nodes.server =
    { pkgs, ... }:
    {
      imports = [ module ];
      services.lsp.fulcrum.mainnet = {
        enable = true;
        dbMem = 256;
      };
      # Offline at genesis, bitcoind stays in IBD and Fulcrum never serves: a tip of any age and any chain work leaves it.
      services.bitcoind.mainnet.extraCmdlineOptions = [
        "-maxtipage=2147483647"
        "-minimumchainwork=0"
      ];
      environment.systemPackages = [
        (pkgs.writers.writePython3Bin "electrum-call" { } (builtins.readFile ./electrum-call.py))
      ];
    };

  testScript =
    { nodes, ... }:
    let
      inherit (nodes.server.services.lsp.bitcoind.mainnet) rpc;
      bitcoind = nodes.server.services.bitcoind.mainnet;
      inherit (nodes.server.services.lsp.fulcrum.mainnet) port;
      call = "electrum-call 127.0.0.1 ${toString port}";
      cli = "runuser -u ${bitcoind.user} -- ${bitcoind.package}/bin/bitcoin-cli -datadir=${bitcoind.dataDir} -rpcport=${toString rpc.port} -rpccookiefile=${rpc.cookieFile}";
    in
    ''
      import hashlib
      import json

      server.wait_for_open_port(${toString port})

      assert json.loads(server.succeed("${call} server.version '[\"test\", \"1.6\"]'")) == ["Fulcrum 2.1.4", "1.6"]

      # Height 0, and the header Fulcrum indexed hashes to mainnet's genesis block.
      tip = json.loads(server.succeed("${call} blockchain.headers.subscribe"))
      assert tip["height"] == 0, tip
      header_hash = hashlib.sha256(hashlib.sha256(bytes.fromhex(tip["hex"])).digest()).digest()[::-1].hex()
      assert header_hash == "000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f", header_hash

      server.succeed("journalctl -u fulcrum-mainnet | grep -q 'DB memory: 256.00 MiB'")

      indexes = json.loads(server.succeed("${cli} getindexinfo"))
      assert "txindex" in indexes, indexes

      # Loopback alone, the Electrum port only.
      pid = server.succeed("systemctl show -P MainPID fulcrum-mainnet").strip()
      listeners = server.succeed(f"ss -Hltnp | grep 'pid={pid},' | awk '{{print $4}}'").split()
      assert listeners == ["127.0.0.1:${toString port}"], listeners

      server.succeed("systemd-analyze security --threshold=11 fulcrum-mainnet.service")
    '';
}
