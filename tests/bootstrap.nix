# Spec: specs/deployment-and-bootstrap.md: lsp bootstrap takes a full-lsp on regtest through two channel opens to ready, and a wallet-backend to ready at once.
{ module, ldkServer }:
let
  # An LDK peer on its own bitcoind, which follows the node's chain.
  peer =
    name: mnemonic:
    {
      lib,
      nodes,
      pkgs,
      ...
    }:
    {
      imports = [ ldkServer ];
      environment.systemPackages = [ pkgs.jq ];
      virtualisation.memorySize = 1024;
      services.lsp.ldk-server.regtest = {
        enable = true;
        alias = name;
        bindAddress = "::";
        firewall.interfaces = [ "eth1" ];
      };
      # By address: Core refuses the test network's IPv6, which its name resolves to first.
      services.bitcoind.regtest.extraCmdlineOptions = [
        "-addnode=${nodes.node.networking.primaryIPAddress}:18444"
      ];
      # ldk-server takes a `keys_mnemonic` it finds over a new one, which fixes the node id the fixture names.
      systemd.tmpfiles.rules = [
        "d /var/lib/ldk-server-regtest 0700 ldk-server-regtest ldk-server-regtest - -"
        "f /var/lib/ldk-server-regtest/keys_mnemonic 0600 ldk-server-regtest ldk-server-regtest - ${lib.concatStringsSep " " mnemonic}"
      ];
    };
  # BIP39's test vectors for entropy 0x00 x32 and 0xff x32.
  words =
    n: word: last:
    builtins.genList (_: word) n ++ [ last ];
  prelude = ''
    import json

    BTC = "bitcoin-cli-regtest"


    def bootstrap(machine, flags=""):
        status, out = machine.execute(f"lsp bootstrap --once --json {flags}")
        lines = out.splitlines()
        t.assertEqual(len(lines), 1, out)
        return status, json.loads(lines[0])


    def ready(machine):
        status, report = bootstrap(machine)
        t.assertEqual(status, 0, report)
        t.assertEqual((report["ok"], report["status"], report["pause"]), (True, "ready", None), report)
        return report
  '';
in
{
  full-lsp = {
    name = "bootstrap-full-lsp";

    nodes = {
      node =
        { pkgs, ... }:
        {
          imports = [ module ];
          services.lsp.deployment.configFile = ./fixtures/bootstrap-full.toml;
          services.lsp.bitcoind.regtest.p2p = {
            listen = true;
            firewall.interfaces = [ "eth1" ];
          };
          environment.systemPackages = [ pkgs.jq ];
          virtualisation = {
            memorySize = 2048;
            diskSize = 4096;
          };
        };

      peer1 =
        { pkgs, ... }:
        {
          imports = [ (peer "peer1" (words 23 "abandon" "art")) ];
          # The node's Core has no wallet, so the coins come from this one.
          services.lsp.bitcoind.regtest = {
            wallet = true;
            package = pkgs.bitcoind;
          };
          services.bitcoind.regtest.extraCmdlineOptions = [ "-fallbackfee=0.0001" ];
        };

      peer2 = peer "peer2" (words 23 "zoo" "vote");
    };

    testScript = prelude + ''

      PEER1 = "032713c3f0458d32aa5eeacb5b86e52e9ff64fc96bad34842598f2f909cd337071"
      PEER2 = "0223349fbb14f5ae13da1d42d919ef09da385101e2309643cc284757a23aaa5879"
      CLI = "ldk-server-cli-regtest"
      # Both capacities, 2000 sat of fee buffer and 25000 sat of anchor reserve each.
      NEEDED = 100000 + 150000 + 2 * 2000 + 2 * 25000


      def cli(machine, args):
          return json.loads(machine.succeed(f"{CLI} {args}"))


      def paused(flags, stage, reason):
          status, report = bootstrap(node, flags)
          t.assertEqual(status, 10, report)
          t.assertEqual(report["status"], "paused", report)
          t.assertEqual((report["pause"]["stage"], report["pause"]["reason"]), (stage, reason), report)
          return report


      def states(report):
          return [(p["pubkey"], p["state"]) for p in report["peers"]]


      def channels():
          return sorted(
              (c for c in cli(node, "list-channels")["channels"] if c["is_outbound"]),
              key=lambda c: c["counterparty_node_id"],
          )


      def channel_to(pubkey):
          return f"{CLI} list-channels | jq -e '.channels[] | select(.counterparty_node_id == \"{pubkey}\")"


      def mine(blocks):
          node.succeed(f"{BTC} generatetodescriptor {blocks} 'raw(51)'")
          tip = node.succeed(f"{BTC} getbestblockhash").strip()
          for machine in [node, peer1, peer2]:
              machine.wait_until_succeeds(f"{CLI} get-node-info | grep {tip} >/dev/null", timeout=180)


      def spendable(machine, sats):
          machine.wait_until_succeeds(
              f"{CLI} get-balances | jq -e '.spendable_onchain_balance_sats >= {sats}'", timeout=180
          )


      def send(address, sats):
          txid = peer1.succeed(f"{BTC} -rpcwallet=faucet sendtoaddress {address} {sats / 1e8:.8f}").strip()
          node.wait_until_succeeds(f"{BTC} getmempoolentry {txid}")


      def confirm_funding(report, pubkey):
          state = next(p for p in report["peers"] if p["pubkey"] == pubkey)
          txid = state["funding_txo"].split(":")[0]
          node.wait_until_succeeds(f"{BTC} getmempoolentry {txid}")
          mine(1)
          node.wait_until_succeeds(channel_to(pubkey) + " | .confirmations == 1'")


      node.start()
      peer1.start()
      peer2.start()
      for machine in [node, peer1, peer2]:
          machine.wait_for_unit("multi-user.target")
          machine.wait_for_unit("bitcoind-regtest.service")
          machine.wait_for_unit("ldk-server-regtest.service")

      with subtest("sync pauses a chain still in initial block download"):
          status, report = bootstrap(node)
          t.assertEqual((status, report["pause"]["stage"]), (10, "sync"), report)

      with subtest("sync passes once the services are healthy and the chain is synced"):
          peer1.succeed(f"{BTC} createwallet faucet")
          address = peer1.succeed(f"{BTC} -rpcwallet=faucet getnewaddress").strip()
          peer1.wait_until_succeeds(f"{BTC} getconnectioncount | grep -x 1 >/dev/null")
          node.wait_until_succeeds(f"{BTC} getconnectioncount | grep -x 2 >/dev/null")
          peer1.succeed(f"{BTC} generatetoaddress 101 {address}")
          # Mining on the node before it has these would fork the chain.
          node.wait_until_succeeds(f"{BTC} getblockcount | grep -x 101 >/dev/null")
          mine(1)
          node.wait_until_succeeds(
              "{ lsp bootstrap --once --json || true; } | jq -e '.stages.sync == \"done\"'", timeout=300
          )
          for machine, pubkey in [(peer1, PEER1), (peer2, PEER2)]:
              t.assertEqual(cli(machine, "get-node-info")["node_id"], pubkey)
              send(cli(machine, "onchain-receive")["address"], 100000)
          mine(1)
          spendable(peer1, 25000)
          spendable(peer2, 25000)

      with subtest("seed waits for the operator"):
          report = paused("", "seed", "seed_backup_required")
          t.assertEqual(report["stages"]["sync"], "done", report)

      with subtest("fund pauses with one deposit address"):
          report = paused("--confirm-seed-backup", "fund", "awaiting_funds")
          t.assertEqual(report["stages"]["seed"], "done", report)
          pause = report["pause"]
          t.assertEqual((pause["spendable_sats"], pause["needed_sats"]), (0, NEEDED), report)
          deposit = pause["deposit_address"]
          again = paused("", "fund", "awaiting_funds")
          t.assertEqual(again["pause"]["deposit_address"], deposit, again)
          t.assertEqual(channels(), [])

      with subtest("a deposit of exactly the needed sats opens the first peer alone"):
          send(deposit, NEEDED)
          mine(1)
          spendable(node, NEEDED)
          report = paused("", "channels", "awaiting_confirmations")
          t.assertEqual(report["pause"]["pubkey"], PEER1, report)
          t.assertEqual(states(report), [(PEER1, "opened"), (PEER2, "unopened")])
          t.assertEqual([c["counterparty_node_id"] for c in channels()], [PEER1])
          again = paused("", "channels", "awaiting_confirmations")
          t.assertEqual(again["pause"]["pubkey"], PEER1, again)
          t.assertEqual(len(channels()), 1)

      # An LDK peer asks for 6 confirmations before channel_ready, so the announced
      # channel is never ready and short of its announcement depth here.
      with subtest("the second open waits for the first to be ready and announced"):
          confirm_funding(report, PEER1)
          paused("", "channels", "awaiting_confirmations")
          mine(4)
          node.wait_until_succeeds(channel_to(PEER1) + " | .confirmations == 5'")
          paused("", "channels", "awaiting_confirmations")
          t.assertEqual(len(channels()), 1)
          mine(1)
          node.wait_until_succeeds(channel_to(PEER1) + " | .is_usable and .confirmations == 6'")
          report = paused("", "channels", "awaiting_confirmations")
          t.assertEqual(report["pause"]["pubkey"], PEER2, report)
          t.assertEqual(states(report), [(PEER1, "opened"), (PEER2, "opened")])
          t.assertEqual([c["counterparty_node_id"] for c in channels()], [PEER2, PEER1])

      with subtest("ready once both channels are"):
          confirm_funding(report, PEER2)
          mine(5)
          node.wait_until_succeeds(channel_to(PEER2) + " | .is_usable and .confirmations == 6'")
          report = ready(node)
          t.assertEqual(
              report["stages"],
              {"sync": "done", "seed": "done", "channels": "done", "fund": "done", "verify": "done"},
          )
          t.assertEqual(report["node_id"], cli(node, "get-node-info")["node_id"])
          t.assertEqual(report["lsps2"]["lsps2_ceiling_sats"], 500000, report)
          t.assertEqual(report["unverified"], ["lsps2_jit_open", "inbound_liquidity"])
          opened = channels()
          t.assertEqual([c["is_announced"] for c in opened], [True, True])
          t.assertEqual([int(c["channel_value_sats"]) for c in opened], [150000, 100000])

      with subtest("a rerun opens nothing"):
          ready(node)
          t.assertEqual(
              [c["user_channel_id"] for c in channels()], [c["user_channel_id"] for c in opened]
          )

      with subtest("a closed channel is not reopened by itself"):
          first = opened[1]
          node.succeed(f"{CLI} close-channel {first['user_channel_id']} {PEER1}")
          node.wait_until_succeeds(f"{BTC} getrawmempool | jq -e 'length > 0'")
          mine(1)
          node.wait_until_fails(channel_to(PEER1) + "'")
          report = paused("", "channels", "peer_previously_closed")
          t.assertEqual(report["pause"]["pubkey"], PEER1, report)
          t.assertEqual([c["counterparty_node_id"] for c in channels()], [PEER2])
    '';
  };

  wallet = {
    name = "bootstrap-wallet";

    nodes = {
      walletBackend = {
        imports = [ module ];
        services.lsp.deployment.configFile = ./fixtures/deployment-wallet.toml;
        virtualisation = {
          memorySize = 2048;
          diskSize = 4096;
        };
      };
    };

    testScript = prelude + ''

      walletBackend.start()
      walletBackend.wait_for_unit("multi-user.target")
      walletBackend.wait_for_unit("bitcoind-regtest.service")
      walletBackend.wait_until_succeeds(f"{BTC} generatetodescriptor 1 'raw(51)'")
      walletBackend.wait_for_unit("esplora-regtest.service")
      walletBackend.wait_for_unit("vss-server-regtest.service")
      walletBackend.succeed("systemctl start vss-regtest-postgresql-backup-check.service")
      walletBackend.wait_until_succeeds("lsp bootstrap --once --json", timeout=300)
      report = ready(walletBackend)
      t.assertEqual(
          report["stages"],
          {"sync": "done", "seed": "skipped", "channels": "skipped", "fund": "skipped", "verify": "skipped"},
      )
      t.assertEqual((report["node_id"], report["peers"], report["balances"]), (None, [], None), report)
    '';
  };
}
