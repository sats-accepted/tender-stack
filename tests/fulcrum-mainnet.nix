# Spec: specs/architecture.md: Fulcrum on mainnet over an offline bitcoind, on loopback by default, its database on a host's bind mount.
{ module }:
let
  database = "/var/lib/private/fulcrum-mainnet";
  source = "/mnt/hdd/fulcrum-mainnet";
in
{
  name = "fulcrum-mainnet";

  nodes.server =
    { pkgs, ... }:
    {
      imports = [ module ];
      services.tender-stack.fulcrum.mainnet = {
        enable = true;
        dbMem = 256;
      };
      # Offline at genesis, bitcoind stays in IBD and Fulcrum never serves: a tip of any age and any chain work leaves it.
      services.bitcoind.mainnet.extraCmdlineOptions = [
        "-maxtipage=2147483647"
        "-minimumchainwork=0"
      ];
      virtualisation = {
        emptyDiskImages = [ 512 ];
        fileSystems = {
          "/mnt/hdd" = {
            device = "/dev/vdb";
            fsType = "ext4";
            autoFormat = true;
          };
          # The host's part: a directory on another disk, bound over the database directory.
          ${database} = {
            device = source;
            fsType = "none";
            options = [
              "bind"
              "nofail"
            ];
            depends = [ "/mnt/hdd" ];
          };
        };
      };
      environment.systemPackages = [
        (pkgs.writers.writePython3Bin "electrum-call" { } (builtins.readFile ./electrum-call.py))
      ];
    };

  testScript =
    { nodes, ... }:
    let
      inherit (nodes.server.services.tender-stack.bitcoind.mainnet) rpc;
      bitcoind = nodes.server.services.bitcoind.mainnet;
      inherit (nodes.server.services.tender-stack.fulcrum.mainnet) port;
      call = "electrum-call 127.0.0.1 ${toString port}";
      cli = "runuser -u ${bitcoind.user} -- ${bitcoind.package}/bin/bitcoin-cli -datadir=${bitcoind.dataDir} -rpcport=${toString rpc.port} -rpccookiefile=${rpc.cookieFile}";
    in
    ''
      import hashlib
      import json

      bind = server.succeed("systemd-escape -p --suffix=mount ${database}").strip()
      server.wait_for_open_port(${toString port})

      # The database is on the other disk, in the bind's source, which systemd made at boot.
      assert server.succeed("findmnt -n -o SOURCE --target ${database}").strip() == "/dev/vdb[/fulcrum-mainnet]"
      server.succeed("test -n \"$(ls -A ${source})\"")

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

      # When the other disk fails to mount, the unit does not start, and nothing lands on the root disk.
      since = server.succeed("date +%s").strip()
      server.succeed(f"systemctl stop fulcrum-mainnet '{bind}' mnt-hdd.mount")
      server.succeed("mkdir -p /run/systemd/system/mnt-hdd.mount.d && printf '[Mount]\\nType=xfs\\n' > /run/systemd/system/mnt-hdd.mount.d/broken.conf && systemctl daemon-reload")
      server.fail("systemctl start fulcrum-mainnet")
      server.succeed(f"journalctl --since @{since} -o cat | grep -F 'Dependency failed for Fulcrum, an Electrum server over bitcoind-mainnet.'")
      server.fail("findmnt ${database}")
      server.succeed("test -d ${database} && test -z \"$(ls -A ${database})\" && test ! -e ${source}")
    '';
}
