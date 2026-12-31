# Spec: specs/architecture.md: bitcoind, a mainnet, a mutinynet and a regtest instance (nixpkgs' bitcoind, with its wallet, loaded once `wallet` is on) on one host, started offline at their genesis blocks,
# mainnet's block files on a disk of their own, its REST on and an RPC user, and mutinynet's user from a password file.
{ module }:
let
  blocksDir = "/mnt/hdd/bitcoind";
  # Test-only: share/rpcauth/rpcauth.py probe test-only-password
  password = "test-only-password";
  passwordFile = "/etc/bitcoind-probe-password";

  # What each network's getblockchaininfo reports at genesis.
  networks = {
    mainnet = {
      flag = "";
      chain = "main";
      genesis = "000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f";
    };
    regtest = {
      flag = "-regtest";
      chain = "regtest";
      genesis = "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206";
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

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ module ];
      services.tender-stack.bitcoind = builtins.mapAttrs (_: _: { enable = true; }) networks // {
        regtest = {
          enable = true;
          package = pkgs.bitcoind;
        };
        mainnet = {
          enable = true;
          inherit blocksDir;
          rest.enable = true;
          rpc.users.probe = {
            passwordHMAC = "266fe04e9f20108a8feb5865ffc98f12$3ed5180ede73841c49950caf2af0bc19e890c76efcbba8ae00f93c76e699e2b5";
            calls = [ "getblockcount" ];
          };
        };
        mutinynet = {
          enable = true;
          rpc.users.probe = {
            inherit passwordFile;
            calls = [ "getblockcount" ];
          };
        };
      };
      # A copy, root's alone, ending in the newline an editor leaves.
      environment.etc."bitcoind-probe-password" = {
        text = "${password}\n";
        mode = "0600";
      };
      virtualisation = {
        memorySize = 2048;
        emptyDiskImages = [ 512 ];
        fileSystems."/mnt/hdd" = {
          device = "/dev/vdb";
          fsType = "ext4";
          autoFormat = true;
        };
      };
      # The host's part: the directory exists and belongs to the unit's user.
      systemd.tmpfiles.rules = [ "d ${blocksDir} 0750 bitcoind-mainnet bitcoind-mainnet - -" ];
      environment.systemPackages = [ pkgs.curl ];
      users.users.operator = {
        isNormalUser = true;
        extraGroups = map (name: "bitcoind-${name}-rpc") (builtins.attrNames networks);
      };
      specialisation.wallet.configuration.services.tender-stack.bitcoind.regtest.wallet = true;
    };

  testScript =
    { nodes, ... }:
    let
      instances = builtins.mapAttrs (
        name: network:
        let
          bitcoind = nodes.machine.services.bitcoind.${name};
          inherit (nodes.machine.services.tender-stack.bitcoind.${name}) rpc;
        in
        network
        // {
          inherit (bitcoind) user;
          inherit (rpc) cookieFile group port;
          cookieDir = dirOf rpc.cookieFile;
          cli = "runuser -u ${bitcoind.user} -- ${bitcoind.package}/bin/bitcoin-cli ${network.flag} -datadir=${bitcoind.dataDir} -rpcport=${toString rpc.port} -rpccookiefile=${rpc.cookieFile}";
        }
      ) networks;
      inherit (nodes.machine.services.bitcoind) mainnet mutinynet;
      inherit (nodes.machine.users.users) operator;
      homes = builtins.mapAttrs (_: n: nodes.machine.users.users.${n.user}.home) instances;
    in
    ''
      import json
      import shlex

      instances = json.loads('${builtins.toJSON instances}')
      homes = json.loads('${builtins.toJSON homes}')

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
          # Mainnet's and mutinynet's builds have no wallet; regtest's has one, under -disablewallet.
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

          # /run and /dev are read-only inside the unit, and core dumps are disabled.
          assert machine.succeed(f"systemctl show -P LimitCORE {unit}").strip() == "0", name
          for d in ["/run", "/dev/shm", "/dev/mqueue", "/dev/hugepages"]:
              if d == "/dev/hugepages" and machine.execute(f"nsenter -t {pid} -m test -d {d}")[0] != 0:
                  continue
              status, out = machine.execute(f"nsenter -t {pid} -m touch {d}/probe 2>&1")
              assert status != 0 and "Read-only file system" in out, (name, d, out)

          machine.succeed(f"systemd-analyze security --threshold=14 {unit}.service")

      # Test-only: a config that moves the call off loopback's listener and replaces the cookie.
      hostile = "printf 'rpcconnect=127.0.0.2\nrpcpassword=bogus\n' > {home}/.bitcoin/bitcoin.conf"
      machine.succeed("mkdir -p /tmp/evil/.bitcoin && " + hostile.format(home="/tmp/evil"))
      machine.succeed("runuser -u operator -- mkdir -p ${operator.home}/.bitcoin")
      machine.succeed("runuser -u operator -- sh -c " + shlex.quote(hostile.format(home="${operator.home}")))

      for name, n in instances.items():
          wrapper = f"bitcoin-cli-{name}"
          for call in [f"HOME=/tmp/evil {wrapper}", f"runuser -u operator -- {wrapper}"]:
              info = json.loads(machine.succeed(f"{call} getblockchaininfo"))
              assert info["chain"] == n["chain"], (call, info)

          # -conf overrides -noconf, and the path it then names shows whose HOME root's call used.
          status, out = machine.execute(f"HOME=/tmp/evil {wrapper} -conf=bitcoin.conf getblockcount 2>&1")
          home = homes[name]
          assert status != 0 and f'"{home}/.bitcoin/bitcoin.conf" could not be opened' in out, (name, out)

          status, out = machine.execute(f"runuser -u nobody -- {wrapper} getblockcount 2>&1")
          assert status != 0 and "Failed to read cookie file and no rpcpassword was specified" in out, (name, out)

          # Root drops to bitcoind's user, which cannot read a root-only copy of the cookie.
          machine.succeed(f"install -m 0600 {n['cookieFile']} /root/{name}.cookie")
          status, out = machine.execute(f"{wrapper} -rpccookiefile=/root/{name}.cookie getblockcount 2>&1")
          assert status != 0 and "Failed to read cookie file" in out, (name, out)

      # The control: with neither -noconf nor -rpcconnect the operator's config takes the call elsewhere.
      regtest_cli = instances["regtest"]
      status, out = machine.execute(f"runuser -u operator -- ${nodes.machine.services.bitcoind.regtest.package}/bin/bitcoin-cli -regtest -rpccookiefile={regtest_cli['cookieFile']} getblockcount 2>&1")
      assert status != 0 and "127.0.0.2" in out, out

      # Block files on the other disk; chain state and block index in the data directory.
      machine.succeed("test -s ${blocksDir}/blocks/blk00000.dat")
      machine.succeed("test -d /var/lib/bitcoind-mainnet/blocks/index -a -d /var/lib/bitcoind-mainnet/chainstate")
      machine.fail("ls /var/lib/bitcoind-mainnet/blocks/blk*.dat")
      assert "mnt-hdd.mount" in machine.succeed("systemctl show -P RequiresMountsFor -P Requires bitcoind-mainnet").split(), "no mount dependency"

      # Without the directory, systemd fails the start before bitcoind runs.
      machine.succeed("systemctl stop bitcoind-mainnet && mv ${blocksDir} ${blocksDir}.aside")
      machine.fail("systemctl start bitcoind-mainnet")
      machine.succeed("journalctl -u bitcoind-mainnet -o cat | grep -F 'Failed to set up mount namespacing: ${blocksDir}: No such file or directory'")
      machine.succeed("mv ${blocksDir}.aside ${blocksDir} && systemctl start bitcoind-mainnet")

      # REST answers without credentials where it is on, and is absent where it is not.
      rest = "runuser -u nobody -- curl -s http://127.0.0.1:{port}/rest/chaininfo.json"
      info = json.loads(machine.succeed(rest.format(port=instances["mainnet"]["port"]) + " -f"))
      assert info["chain"] == "main", info
      status = machine.succeed(rest.format(port=instances["mutinynet"]["port"]) + " -o /dev/null -w '%{http_code}'")
      assert status == "404", status

      # The user calls its calls alone, from outside rpc.group.
      probe = "runuser -u nobody -- ${mainnet.package}/bin/bitcoin-cli -rpcport=${toString mainnet.rpc.port} -rpcuser=probe -rpcpassword=${password}"
      assert machine.succeed(f"{probe} getblockcount").strip() == "0"
      status, out = machine.execute(f"{probe} stop 2>&1")
      assert status != 0 and "server returned HTTP error 403" in out, out

      # The same from a password file: its HMAC, never the password, in a file bitcoind's user alone reads.
      authFile = "/run/bitcoind-mutinynet/rpcauth.conf"
      fileProbe = "runuser -u nobody -- ${mutinynet.package}/bin/bitcoin-cli -signet -rpcport=${toString nodes.machine.services.tender-stack.bitcoind.mutinynet.rpc.port} -rpcuser=probe -rpcpassword=${password}"
      assert machine.succeed(f"{fileProbe} getblockcount").strip() == "0"
      status, out = machine.execute(f"{fileProbe} stop 2>&1")
      assert status != 0 and "server returned HTTP error 403" in out, out
      assert machine.succeed(f"stat -c '%a %U' {authFile}").split() == ["600", "bitcoind-mutinynet"]
      machine.fail(f"grep -F ${password} {authFile}")

      # A missing or empty password file skips its user alone: bitcoind starts, refuses the user, serves the cookie.
      machine.succeed("mv ${passwordFile} ${passwordFile}.aside")
      def refused(credentials):
          return machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -u {credentials} -d '{{\"method\":\"getblockcount\"}}' http://127.0.0.1:${toString nodes.machine.services.tender-stack.bitcoind.mutinynet.rpc.port}/") == "401"

      for setup, reasons in [
          ("true", ["${passwordFile}: No such file or directory", "skipping RPC user probe: cannot read ${passwordFile}"]),
          ("install -m 0600 /dev/null ${passwordFile}", ["skipping RPC user probe: ${passwordFile} is empty"]),
      ]:
          machine.succeed(f"{setup} && systemctl restart bitcoind-mutinynet")
          invocation = machine.succeed("systemctl show -P InvocationID bitcoind-mutinynet").strip()
          journal = machine.succeed(f"journalctl _SYSTEMD_INVOCATION_ID={invocation} -o cat")
          assert all(r in journal for r in reasons), (reasons, journal)
          assert refused("probe:${password}") and refused("probe:"), reasons
          assert machine.succeed(f"{instances['mutinynet']['cli']} getblockcount").strip() == "0"

      # Read at bitcoind's start alone: the file's return admits the user only after a restart.
      machine.succeed("mv ${passwordFile}.aside ${passwordFile}")
      assert refused("probe:${password}")
      machine.succeed("systemctl restart bitcoind-mutinynet")
      assert machine.succeed(f"{fileProbe} getblockcount").strip() == "0"

      info = json.loads(machine.succeed(f"{instances['mutinynet']['cli']} getblockchaininfo"))
      assert info["signet_challenge"] == "512102f7561d208dd9ae99bf497273e16f389bdbd6c4742ddb8e6b216e64fa2928ad8f51ae", info
      machine.succeed("journalctl -u bitcoind-mutinynet | grep -F 'Command-line arg: signetblocktime=\"30\"'")

      # Mining needs no wallet: a coinbase to an anyone-can-spend script.
      machine.succeed(f"{instances['regtest']['cli']} generatetodescriptor 1 'raw(51)'")
      assert machine.succeed(f"{instances['regtest']['cli']} getblockcount").strip() == "1"

      # With the wallet option, the same build loads a wallet and serves its calls.
      machine.succeed("/run/current-system/specialisation/wallet/bin/switch-to-configuration test")
      machine.wait_for_unit("bitcoind-regtest.service")
      assert "-disablewallet" not in machine.succeed("systemctl show -P ExecStart bitcoind-regtest")
      regtest = instances["regtest"]["cli"]
      machine.succeed(f"{regtest} -rpcwait createwallet probe")
      address = machine.succeed(f"{regtest} -rpcwallet=probe getnewaddress").strip()
      machine.succeed(f"{regtest} generatetoaddress 101 {address}")
      assert float(machine.succeed(f"{regtest} -rpcwallet=probe getbalance")) == 50, "no mature coinbase"
      machine.succeed("test -d /var/lib/bitcoind-regtest/regtest/wallets/probe")

      # The cookie keeps every call, stop included.
      machine.succeed(f"{instances['mainnet']['cli']} stop")
      machine.wait_until_fails("systemctl is-active bitcoind-mainnet")
    '';
}
