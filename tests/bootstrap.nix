# Spec: specs/deployment-and-bootstrap.md: tender-stack bootstrap takes a full-lsp on regtest through two channel opens to ready, and a wallet-backend to ready at once.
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
      services.tender-stack.ldk-server.regtest = {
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
        status, out = machine.execute(f"tender-stack bootstrap --once --json {flags}")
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
          services.tender-stack.deployment.configFile = ./fixtures/bootstrap-full.toml;
          services.tender-stack.bitcoind.regtest.p2p = {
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
          services.tender-stack.bitcoind.regtest = {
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
              "{ tender-stack bootstrap --once --json || true; } | jq -e '.stages.sync == \"done\"'", timeout=300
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
        services.tender-stack.deployment.configFile = ./fixtures/deployment-wallet.toml;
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
      walletBackend.wait_until_succeeds("tender-stack bootstrap --once --json", timeout=300)
      report = ready(walletBackend)
      t.assertEqual(
          report["stages"],
          {"sync": "done", "seed": "skipped", "channels": "skipped", "fund": "skipped", "verify": "skipped"},
      )
      t.assertEqual((report["node_id"], report["peers"], report["balances"]), (None, [], None), report)
    '';
  };

  edge = {
    name = "bootstrap-edge";

    nodes = {
      node =
        { lib, pkgs, ... }:
        {
          imports = [ module ];
          services.tender-stack.deployment.configFile = ./fixtures/bootstrap-edge.toml;
          specialisation.raised.configuration.services.tender-stack.deployment.configFile =
            lib.mkForce ./fixtures/bootstrap-edge-raised.toml;
          services.tender-stack.bitcoind.regtest.p2p = {
            listen = true;
            firewall.interfaces = [ "eth1" ];
          };
          environment.systemPackages = [ pkgs.jq ];
          virtualisation = {
            memorySize = 2048;
            diskSize = 4096;
          };
        };

      cln =
        {
          config,
          nodes,
          pkgs,
          ...
        }:
        let
          bitcoind = config.services.bitcoind.regtest;
          inherit (config.services.tender-stack.bitcoind.regtest) rpc;
          seedSecret = pkgs.writeShellScript "cln-seed-secret" ''
            mkdir -p /var/lib/cln/regtest
            if [ ! -f /var/lib/cln/regtest/hsm_secret ]; then
              printf '\x11%.0s' $(seq 1 32) > /var/lib/cln/regtest/hsm_secret
              chmod 600 /var/lib/cln/regtest/hsm_secret
            fi
          '';
          clnBitcoinCli = pkgs.writeShellScript "cln-bitcoin-cli" ''
            exec ${bitcoind.package}/bin/bitcoin-cli -rpccookiefile=${rpc.cookieFile} "$@"
          '';
        in
        {
          imports = [ ldkServer ];
          environment.systemPackages = [
            pkgs.clightning
            pkgs.jq
          ];
          virtualisation.memorySize = 1024;
          services.tender-stack.bitcoind.regtest = {
            enable = true;
            wallet = true;
            package = pkgs.bitcoind;
          };
          services.bitcoind.regtest.extraCmdlineOptions = [
            "-addnode=${nodes.node.networking.primaryIPAddress}:18444"
            "-fallbackfee=0.0001"
          ];
          networking.firewall.interfaces.eth1.allowedTCPPorts = [ 19735 ];
          systemd.services.clightning = {
            description = "Core Lightning regtest peer";
            wantedBy = [ "multi-user.target" ];
            requires = [ "bitcoind-regtest.service" ];
            after = [ "bitcoind-regtest.service" ];
            serviceConfig = {
              ExecStartPre = seedSecret;
              ExecStart = "${pkgs.clightning}/bin/lightningd --network=regtest --lightning-dir=/var/lib/cln --bitcoin-datadir=${bitcoind.dataDir} --bitcoin-rpcport=${toString rpc.port} --bitcoin-cli=${clnBitcoinCli} --bind-addr=0.0.0.0:19735 --min-capacity-sat=500000 --funding-confirms=1 --log-level=info";
              Restart = "on-failure";
              RestartSec = "2s";
            };
          };
        };
    };

    testScript = prelude + ''

      CLN = "0205b8d007c289d78758bf5050da97cd4c93a70d8120ec76e69af6d06baf9ae1e4"
      CLI = "ldk-server-cli-regtest"
      CLN_CLI = "lightning-cli --network=regtest --lightning-dir=/var/lib/cln"
      STATE_FILE = "/var/lib/tender-stack-bootstrap/regtest/state.json"
      # Raised capacity (2500000), 2000 sat fee buffer and 25000 sat anchor reserve.
      NEEDED = 2500000 + 2000 + 25000


      def cli(args):
          return json.loads(node.succeed(f"{CLI} {args}"))


      def paused(flags, stage, reason):
          status, report = bootstrap(node, flags)
          t.assertEqual(status, 10, report)
          t.assertEqual(report["status"], "paused", report)
          t.assertEqual((report["pause"]["stage"], report["pause"]["reason"]), (stage, reason), report)
          return report


      def state_peer():
          state = json.loads(node.succeed(f"cat {STATE_FILE}"))
          return next(p for p in state["peers"] if p["pubkey"] == CLN)


      def channels():
          return [c for c in cli("list-channels")["channels"] if c["is_outbound"]]


      def channel_to_cln():
          return f"{CLI} list-channels | jq -e '.channels[] | select(.counterparty_node_id == \"{CLN}\")"


      def mine(blocks):
          node.succeed(f"{BTC} generatetodescriptor {blocks} 'raw(51)'")
          tip = node.succeed(f"{BTC} getbestblockhash").strip()
          height = int(node.succeed(f"{BTC} getblockcount").strip())
          node.wait_until_succeeds(f"{CLI} get-node-info | grep {tip} >/dev/null", timeout=180)
          cln.wait_until_succeeds(f"{CLN_CLI} getinfo | jq -e '.blockheight == {height}'", timeout=180)


      def send(address, sats):
          txid = cln.succeed(f"{BTC} -rpcwallet=faucet sendtoaddress {address} {sats / 1e8:.8f}").strip()
          node.wait_until_succeeds(f"{BTC} getmempoolentry {txid}")


      node.start()
      cln.start()
      for machine in [node, cln]:
          machine.wait_for_unit("multi-user.target")
          machine.wait_for_unit("bitcoind-regtest.service")
      node.wait_for_unit("ldk-server-regtest.service")
      cln.wait_for_unit("clightning.service")

      cln.succeed(f"{BTC} createwallet faucet")
      address = cln.succeed(f"{BTC} -rpcwallet=faucet getnewaddress").strip()
      cln.wait_until_succeeds(f"{BTC} getconnectioncount | grep -x 1 >/dev/null")
      node.wait_until_succeeds(f"{BTC} getconnectioncount | grep -x 1 >/dev/null")
      cln.succeed(f"{BTC} generatetoaddress 101 {address}")
      node.wait_until_succeeds(f"{BTC} getblockcount | grep -x 101 >/dev/null")
      mine(1)
      node.wait_until_succeeds(
          "{ tender-stack bootstrap --once --json || true; } | jq -e '.stages.sync == \"done\"'", timeout=300
      )
      cln.wait_until_succeeds(f"{CLN_CLI} getinfo | jq -e '.id == \"{CLN}\" and .warning_bitcoind_sync == null'", timeout=180)

      report = paused("--confirm-seed-backup", "fund", "awaiting_funds")
      deposit = report["pause"]["deposit_address"]
      send(deposit, NEEDED)
      mine(1)
      node.wait_until_succeeds(
          f"{CLI} get-balances | jq -e '.spendable_onchain_balance_sats >= {NEEDED}'", timeout=180
      )

      with subtest("real CLN peer minimum rejection records blocked_min"):
          report = paused("", "channels", "blocked_below_peer_min")
          pause = report["pause"]
          t.assertEqual(
              (pause["pubkey"], pause["capacity_sats"], pause["observed_min_sats"], pause["kind"]),
              (CLN, 100000, 500000, "usable_capacity"),
              report,
          )
          t.assertIn("which is below 500000sat", pause["last_rejection"], report)
          peer_state = state_peer()
          t.assertEqual(
              (peer_state["state"], peer_state["rejected_capacity_sats"], peer_state["observed_min_sats"], peer_state["kind"]),
              ("blocked_min", 100000, 500000, "usable_capacity"),
              peer_state,
          )
          again = paused("", "channels", "blocked_below_peer_min")
          t.assertEqual(again["pause"]["observed_min_sats"], 500000, again)
          t.assertEqual(channels(), [])

      with subtest("90 s open deadline records outcome_unknown and stays paused until --retry-peer"):
          node.succeed("/run/current-system/specialisation/raised/bin/switch-to-configuration switch")
          node.succeed(
              "cat <<'EOF' > /tmp/stalled-cli\n"
              "#!/bin/sh\n"
              "if [ \"$1\" = \"open-channel\" ]; then\n"
              "  exec sleep 120\n"
              "fi\n"
              "exec /run/current-system/sw/bin/ldk-server-cli-regtest \"$@\"\n"
              "EOF\n"
              "chmod +x /tmp/stalled-cli\n"
              "jq '.tools.ldk_server_cli = \"/tmp/stalled-cli\"' /etc/tender-stack/bootstrap.json > /tmp/stalled-bootstrap.json"
          )
          report = paused("--manifest /tmp/stalled-bootstrap.json", "channels", "open_outcome_unknown")
          t.assertEqual(report["pause"]["pubkey"], CLN, report)
          t.assertEqual(report["pause"]["detail"], "no answer before the deadline", report)
          peer_state = state_peer()
          t.assertEqual(peer_state["state"], "attempting", peer_state)
          again = paused("", "channels", "open_outcome_unknown")
          t.assertEqual((again["pause"]["pubkey"], again["pause"]["detail"]), (CLN, None), again)
          t.assertEqual(channels(), [])

      with subtest("--retry-peer clears outcome_unknown and 60 s wait timeout records timed_out"):
          node.succeed(f"{CLI} connect-peer {CLN} cln:19735")
          cln.succeed("systemctl kill -s SIGSTOP clightning.service")
          report = paused(f"--retry-peer {CLN}", "channels", "open_timed_out")
          t.assertEqual(report["pause"]["pubkey"], CLN, report)
          t.assertTrue(report["pause"]["user_channel_id"], report)
          peer_state = state_peer()
          t.assertEqual(peer_state["state"], "timed_out", peer_state)
          t.assertEqual(peer_state["user_channel_id"], report["pause"]["user_channel_id"], peer_state)
          # Unfunded pending channel in list-channels holds the peer on awaiting_confirmations while state stays timed_out.
          again = paused("", "channels", "awaiting_confirmations")
          t.assertEqual(again["pause"]["pubkey"], CLN, again)
          t.assertEqual(state_peer()["state"], "timed_out", again)

      with subtest("resumed peer completes the timed-out open and pauses on awaiting_announcement_confirmations at 1 conf"):
          cln.succeed("systemctl kill -s SIGCONT clightning.service")
          node.wait_until_succeeds(
              channel_to_cln() + " | .funding_txo != null'",
              timeout=180,
          )
          report = paused("", "channels", "awaiting_confirmations")
          t.assertEqual(report["pause"]["pubkey"], CLN, report)
          peer_state = state_peer()
          t.assertEqual(peer_state["state"], "opened", peer_state)
          txid = peer_state["funding_txo"].split(":")[0]
          node.wait_until_succeeds(f"{BTC} getmempoolentry {txid}")
          mine(1)
          node.wait_until_succeeds(
              channel_to_cln() + " | .is_usable and .is_channel_ready and .is_announced and .confirmations == 1'",
              timeout=180,
          )
          report = paused("", "channels", "awaiting_announcement_confirmations")
          t.assertEqual(report["pause"]["pubkey"], CLN, report)
          mine(5)
          node.wait_until_succeeds(
              channel_to_cln() + " | .is_usable and .confirmations == 6'",
              timeout=180,
          )
          report = ready(node)
          t.assertEqual(
              report["stages"],
              {"sync": "done", "seed": "done", "channels": "done", "fund": "done", "verify": "done"},
          )
          opened = channels()
          t.assertEqual(len(opened), 1, opened)
          t.assertEqual((opened[0]["is_announced"], int(opened[0]["channel_value_sats"])), (True, 2500000), opened)
    '';
  };
}
