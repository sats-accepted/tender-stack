# Spec: specs/architecture.md: Esplora on regtest answers, from across its firewall, every path an ldk-node client calls.
{ module }:
{
  name = "esplora-regtest";

  nodes = {
    server =
      { pkgs, ... }:
      {
        imports = [ module ];
        virtualisation.vlans = [ 1 ];
        environment.systemPackages = [
          pkgs.curl
          pkgs.python3
        ];
        services.tender-stack.esplora.regtest = {
          enable = true;
          bindAddress = "0.0.0.0";
          firewall.interfaces = [ "eth1" ];
        };
        specialisation.tuned.configuration.services.tender-stack.esplora.regtest = {
          monitoringPort = 4224;
          dbBlockCacheMb = 16;
          dbWriteBufferSizeMb = 32;
          dbParallelism = 1;
          cacheIndexFilterBlocks = true;
          initialSyncBatchSize = 50;
        };
      };

    lan =
      { pkgs, ... }:
      {
        virtualisation.vlans = [ 1 ];
        environment.systemPackages = [ pkgs.curl ];
      };
  };

  testScript =
    { nodes, ... }:
    let
      inherit (nodes.server.services.tender-stack.bitcoind.regtest) rpc;
      bitcoind = nodes.server.services.bitcoind.regtest;
      inherit (nodes.server.services.tender-stack.esplora.regtest) port;
      url = "http://${nodes.server.networking.primaryIPAddress}:${toString port}";
      cli = "runuser -u ${bitcoind.user} -- ${bitcoind.package}/bin/bitcoin-cli -regtest -rpcwait -datadir=${bitcoind.dataDir} -rpcport=${toString rpc.port} -rpccookiefile=${rpc.cookieFile}";
    in
    ''
      import hashlib
      import json
      import shlex
      import textwrap

      # ldk-node's zero-fee-commitment probe: a package spending outputs no chain has
      # (lightningdevkit/ldk-node 09dc294 src/chain/mod.rs:42-54, MIT or Apache-2.0).
      PROBE = [
          "0300000000010160d0cdb72f2ddf719f40ca32f44614c67577fc75996140544003915683c34a310000000000fdffffff0201000000000000000451024e73876100000000000022512042731375894dad3b25092cd0f713dc5bee4a71e30a95e1db3d880906d7eba1fa01409327942924218e4eb1635a7cce6706fcb37b8bbb61a2f0b863573566814e09419a3501e02252043bb237d479304632282fe9159db9e9a6ae6ec5bedea9f0f115a97b0e00",
          "0300000000010296f6d302603c6f515582462aa25403eb7651b8184e992b3c20cbc6fa935f019a0000000000ffffffff96f6d302603c6f515582462aa25403eb7651b8184e992b3c20cbc6fa935f019a0100000000fdffffff015660000000000000225120ac18cd599a1be003595854e2eeec18dbe1c92d04b0ba05812d04445e3fcf16bc0001401462a35808d77a164f0a23a84c4721d1545befd09ad19945bb8aa0ea5576953a9699038725f944b1bc429942ef47e6504a554babf022cb15db53be2d8c1dbfe5a97b0e00",
      ]

      def cli(*args):
          return server.succeed("${cli} " + " ".join(f"'{a}'" for a in args)).strip()

      def get(path):
          return lan.succeed(f"curl -sSf ${url}{path}")

      def get_json(path):
          return json.loads(get(path))

      # For retry(), which a raised failure would end.
      def answers(path):
          status, out = lan.execute(f"curl -sSf ${url}{path}")
          return out if status == 0 else None

      def post(path, body, status=200):
          lan.succeed(f"printf %s '{body}' > /tmp/body")
          out = lan.succeed(f"curl -sS -o /tmp/reply -w '%{{http_code}}' --data-binary @/tmp/body ${url}{path}")
          reply = lan.succeed("cat /tmp/reply")
          assert int(out) == status, (path, out, reply)
          return reply

      start_all()
      lan.wait_for_unit("network.target")
      server.wait_for_unit("bitcoind-regtest.service")

      # An anyone-can-spend P2WSH(OP_TRUE): bitcoind here has no wallet, so the test spends by hand.
      script = json.loads(cli("decodescript", "51"))["segwit"]
      address, spk = script["address"], script["hex"]
      scripthash = hashlib.sha256(bytes.fromhex(spk)).hexdigest()

      def spend(outpoints, outputs, version=2):
          unsigned = cli("createrawtransaction", json.dumps(outpoints), json.dumps(outputs))
          if version != 2:
              unsigned = version.to_bytes(4, "little").hex() + unsigned[8:]
          # Segwit marker and flag after the version; each input's witness is the script itself.
          return unsigned[:8] + "0001" + unsigned[8:-8] + "010151" * len(outpoints) + unsigned[-8:]

      def txid(raw):
          return json.loads(cli("decoderawtransaction", raw))["txid"]

      # 110 coinbases to one script: more history than four pages, and a mature first coinbase.
      blocks = json.loads(cli("generatetoaddress", "110", address))
      server.wait_for_open_port(${toString port})

      def at_tip(_):
          return answers("/blocks/tip/height") == "110"

      retry(at_tip)

      with subtest("blocks"):
          assert get("/blocks/tip/hash") == blocks[-1]
          assert get("/block-height/1") == blocks[0]
          recent = get_json("/blocks")
          assert [b["id"] for b in recent] == blocks[::-1][:10], recent
          header = get(f"/block/{blocks[-1]}/header")
          assert header == cli("getblockheader", blocks[-1], "false"), header
          status = get_json(f"/block/{blocks[-1]}/status")
          assert status["in_best_chain"] and status["height"] == 110, status

      with subtest("script history, paged as bdk_esplora pages it"):
          seen, last = [], None
          while True:
              page = get_json(f"/scripthash/{scripthash}/txs" + (f"/chain/{last}" if last else ""))
              seen += [t["txid"] for t in page]
              if len(page) < 25:
                  break
              last = page[-1]["txid"]
          assert len(seen) == 110 and len(set(seen)) == 110, len(seen)

      coinbase = json.loads(cli("getblock", blocks[0]))["tx"][0]

      with subtest("transactions"):
          tx = get_json(f"/tx/{coinbase}")
          assert tx["vout"][0]["scriptpubkey"] == spk, tx
          raw = cli("getrawtransaction", coinbase, "false", blocks[0])
          assert get(f"/tx/{coinbase}/hex") == raw
          assert lan.succeed(f"set -o pipefail; curl -sSf ${url}/tx/{coinbase}/raw | od -An -v -tx1 | tr -d ' \\n'") == raw
          assert get_json(f"/tx/{coinbase}/status")["block_hash"] == blocks[0]
          get(f"/tx/{coinbase}/merkleblock-proof")
          assert get_json(f"/tx/{coinbase}/outspend/0") == {"spent": False}
          assert isinstance(get_json("/fee-estimates"), dict)

      with subtest("broadcast"):
          raw = spend([{"txid": coinbase, "vout": 0}], {address: 49.9999})
          assert post("/tx", raw) == txid(raw)

          def spent(_):
              out = answers(f"/tx/{coinbase}/outspend/0")
              return out is not None and json.loads(out) == {"spent": True, "txid": txid(raw), "vin": 0, "status": {"confirmed": False}}

          retry(spent)

      with subtest("packages"):
          # A zero-fee v3 parent that only its child's fee carries in.
          second = json.loads(cli("getblock", blocks[1]))["tx"][0]
          parent = spend([{"txid": second, "vout": 0}], {address: 50}, version=3)
          child = spend([{"txid": txid(parent), "vout": 0}], {address: 49.9999}, version=3)
          result = json.loads(post("/txs/package", json.dumps([parent, child])))
          assert result["package_msg"] == "success", result

          def pending(_):
              return answers(f"/tx/{txid(child)}/status") is not None

          retry(pending)
          assert get_json(f"/tx/{txid(child)}/status")["confirmed"] is False

          # The probe's inputs exist nowhere: bitcoind answers a result, so the client reads support.
          result = json.loads(post("/txs/package", json.dumps(PROBE)))
          assert result["package_msg"] == "transaction failed", result

      with subtest("the server follows bitcoind through a restart, which rewrites the cookie"):
          pid = server.succeed("systemctl show -P MainPID esplora-regtest").strip()
          # Down past electrs' 5 s main-loop poll, so a request fails and reconnects even if its connection was due a recycle.
          server.succeed("systemctl stop bitcoind-regtest.service")
          server.sleep(10)
          server.succeed("systemctl start bitcoind-regtest.service")
          mined = json.loads(cli("generatetoaddress", "1", address))

          def follows(_):
              return answers("/blocks/tip/hash") == mined[0]

          retry(follows)
          # The same process, reconnected: neither exited nor restarted by systemd.
          assert server.succeed("systemctl show -P MainPID esplora-regtest").strip() == pid
          assert server.succeed("systemctl show -P NRestarts esplora-regtest").strip() == "0"
          server.succeed("journalctl -u esplora-regtest | grep -q 'reconnecting to bitcoind'")

      with subtest("a pooled RPC connection idle past bitcoind's timeout costs a client no wait"):
          get("/fee-estimates")
          since = server.succeed("date +%s").strip()
          # Past bitcoind's 30 s -rpcservertimeout and electrs' 60 s fee cache (a5e1bd6 src/new_index/query.rs:27),
          # so the next call asks bitcoind again over the idle pool (src/daemon.rs:1538-1559, 1819-1826).
          server.sleep(65)
          took = float(lan.succeed("curl -sSf -o /dev/null -w '%{time_total}' ${url}/fee-estimates"))
          assert took < 1, took
          journal = server.succeed(f"journalctl -u esplora-regtest --since @{since} -o cat")
          # Regtest has no fee data: the refresh logs one such line per target it asked bitcoind about.
          assert "failed estimating fee" in journal, journal
          assert "reconnecting to bitcoind" not in journal, journal

      with subtest("listeners: the API on its address, electrs' others on loopback alone"):
          pid = server.succeed("systemctl show -P MainPID esplora-regtest").strip()
          listeners = server.succeed(f"ss -Hltnp | grep 'pid={pid},' | awk '{{print $4}}'").split()
          assert "0.0.0.0:${toString port}" in listeners, listeners
          others = [a for a in listeners if a != "0.0.0.0:${toString port}"]
          assert len(others) == 2 and all(a.startswith("127.0.0.1:") for a in others), listeners

      with subtest("each mode's index in its own directory"):
          server.succeed("test -d /var/lib/private/esplora-regtest/light/regtest")
          server.fail("test -e /var/lib/private/esplora-regtest/full")

      with subtest("hardening"):
          assert server.succeed("systemctl show -P LimitCORE esplora-regtest").strip() == "0"
          pid = server.succeed("systemctl show -P MainPID esplora-regtest").strip()
          for d in ["/run", "/dev/shm", "/dev/mqueue", "/dev/hugepages"]:
              if d == "/dev/hugepages" and server.execute(f"nsenter -t {pid} -m test -d {d}")[0] != 0:
                  continue
              status, out = server.execute(f"nsenter -t {pid} -m touch {d}/probe 2>&1")
              assert status != 0 and "Read-only file system" in out, (d, out)

      server.succeed("systemd-analyze security --threshold=11 esplora-regtest.service")

      with subtest("monitoringPort and tuning flags"):
          server.succeed("/run/current-system/specialisation/tuned/bin/switch-to-configuration switch")
          server.wait_for_unit("esplora-regtest.service")
          server.wait_for_open_port(4224)
          server.wait_for_open_port(${toString port})
          pid = server.succeed("systemctl show -P MainPID esplora-regtest").strip()
          cmdline = server.succeed(f"tr '\\0' ' ' < /proc/{pid}/cmdline")
          for flag in [
              "--monitoring-addr=127.0.0.1:4224",
              "--db-block-cache-mb=16",
              "--db-write-buffer-size-mb=32",
              "--db-parallelism=1",
              "--cache-index-filter-blocks",
              "--initial-sync-batch-size=50",
          ]:
              assert flag in cmdline, (flag, cmdline)
          listeners = server.succeed(f"ss -Hltnp | grep 'pid={pid},' | awk '{{print $4}}'").split()
          assert "0.0.0.0:${toString port}" in listeners, listeners
          assert "127.0.0.1:4224" in listeners, listeners
          others = [a for a in listeners if a not in ("0.0.0.0:${toString port}", "127.0.0.1:4224")]
          assert len(others) == 1 and others[0].startswith("127.0.0.1:"), listeners
          retry(lambda _: "tip_height 111" in server.succeed("curl -sSf http://127.0.0.1:4224/"))
          metrics = server.succeed("curl -sSf http://127.0.0.1:4224/")
          assert "process_memory_rss" in metrics, metrics
          lan.fail("curl -sSf --connect-timeout 3 http://${nodes.server.networking.primaryIPAddress}:4224/")
          assert get("/blocks/tip/height") == "111"

      with subtest("monitoringPort bind conflict and systemd restart recovery"):
          assert server.succeed("systemctl show -P RestartUSec esplora-regtest").strip() == "30s"
          server.succeed("systemctl stop esplora-regtest.service")
          since = server.succeed("date +%s").strip()
          server.succeed(
              "systemd-run --unit=port-blocker python3 -c "
              "\"import socket, time; s = socket.socket(); s.bind(('127.0.0.1', 4224)); s.listen(1); time.sleep(300)\""
          )
          server.wait_for_open_port(4224)
          server.succeed("systemctl start esplora-regtest.service")
          retry(lambda _: server.succeed("systemctl show -P SubState esplora-regtest").strip() == "auto-restart")
          lan.fail("curl -sSf --connect-timeout 2 ${url}/blocks/tip/height")
          retry(
              lambda _: "failed to start monitoring HTTP server at 127.0.0.1:4224"
              in server.succeed(f"journalctl -u esplora-regtest --since @{since} -o cat")
          )
          server.succeed("systemctl stop port-blocker.service")
          retry(
              lambda _: int(server.succeed("systemctl show -P NRestarts esplora-regtest").strip()) >= 1
              and server.succeed("systemctl show -P SubState esplora-regtest").strip() == "running"
          )
          server.wait_for_open_port(4224)
          server.wait_for_open_port(${toString port})
          assert get("/blocks/tip/height") == "111"
          metrics = server.succeed("curl -sSf http://127.0.0.1:4224/metrics")
          assert "tip_height 111" in metrics, metrics

      with subtest("SIGKILL during initial-sync compaction recovers on restart"):
          extra_blocks = json.loads(cli("generatetoaddress", "400", address))
          target_height = 111 + len(extra_blocks)
          target_tip = extra_blocks[-1]
          last_coinbase = json.loads(cli("getblock", target_tip))["tx"][0]

          history_db = "/var/lib/esplora-regtest/light/regtest/newindex/history"
          txstore_db = "/var/lib/esplora-regtest/light/regtest/newindex/txstore"
          cache_db = "/var/lib/esplora-regtest/light/regtest/newindex/cache"

          # Intercept stdout/stderr over a FIFO under SCHED_FIFO because journalctl -f lags past history compaction.
          # Pin both processes to CPU 0 so SCHED_FIFO preempts electrs on multi-vCPU VMs.
          kill_during_compaction = textwrap.dedent("""\
              import errno, os, select, signal, subprocess, sys, time

              fifo_path = "/run/esplora-kill.fifo"
              dropin_dir = "/run/systemd/system/esplora-regtest.service.d"
              dropin_path = os.path.join(dropin_dir, "kill-hook.conf")

              for path in (fifo_path, dropin_path):
                  if os.path.exists(path):
                      os.unlink(path)
              os.makedirs(dropin_dir, exist_ok=True)
              os.mkfifo(fifo_path, 0o600)
              with open(dropin_path, "w") as f:
                  f.write(
                      "[Service]\\n"
                      "CPUAffinity=0\\n"
                      f"StandardOutput=file:{fifo_path}\\n"
                      f"StandardError=file:{fifo_path}\\n"
                  )
              subprocess.check_call(["systemctl", "daemon-reload"])

              fd = os.open(fifo_path, os.O_RDWR | os.O_NONBLOCK)
              captured = bytearray()
              try:
                  subprocess.check_call(["systemctl", "start", "esplora-regtest.service"])
                  os.sched_setaffinity(0, {0})
                  os.sched_setscheduler(0, os.SCHED_FIFO, os.sched_param(50))
                  pid = 0
                  buf = b""
                  deadline = time.monotonic() + 60.0
                  killed = False
                  while time.monotonic() < deadline:
                      ready, _, _ = select.select([fd], [], [], 0.05)
                      if not ready:
                          if pid == 0:
                              pid = int(subprocess.check_output(["systemctl", "show", "-P", "MainPID", "esplora-regtest"]).decode().strip())
                          continue
                      try:
                          chunk = os.read(fd, 4096)
                      except BlockingIOError:
                          continue
                      if not chunk:
                          continue
                      captured.extend(chunk)
                      buf += chunk
                      if pid == 0:
                          pid = int(subprocess.check_output(["systemctl", "show", "-P", "MainPID", "esplora-regtest"]).decode().strip())
                      while b"\\n" in buf:
                          raw_line, buf = buf.split(b"\\n", 1)
                          line = raw_line.decode("utf-8", errors="replace")
                          if "full-compaction sentinel 'F' set" in line and "/newindex/txstore" in line:
                              assert pid > 0, "MainPID was 0 at kill time"
                              os.kill(pid, signal.SIGKILL)
                              killed = True
                              break
                      if killed:
                          break
                  else:
                      raise AssertionError("timed out waiting for txstore sentinel")

                  os.sched_setscheduler(0, os.SCHED_OTHER, os.sched_param(0))
                  drain_deadline = time.monotonic() + 2.0
                  while time.monotonic() < drain_deadline:
                      while True:
                          try:
                              chunk = os.read(fd, 4096)
                          except BlockingIOError:
                              break
                          if not chunk:
                              break
                          captured.extend(chunk)
                      try:
                          os.kill(pid, 0)
                      except OSError as exc:
                          if exc.errno == errno.ESRCH:
                              break
                      time.sleep(0.01)
                  while True:
                      try:
                          chunk = os.read(fd, 4096)
                      except BlockingIOError:
                          break
                      if not chunk:
                          break
                      captured.extend(chunk)
              finally:
                  os.sched_setscheduler(0, os.SCHED_OTHER, os.sched_param(0))
                  os.close(fd)
                  for path in (fifo_path, dropin_path):
                      if os.path.exists(path):
                          os.unlink(path)
                  if os.path.isdir(dropin_dir):
                      os.rmdir(dropin_dir)
                  subprocess.check_call(["systemctl", "daemon-reload"])
              sys.stdout.write(captured.decode("utf-8", errors="replace"))
          """)

          for attempt in range(3):
              server.succeed("systemctl stop esplora-regtest.service")
              server.succeed("rm -rf /var/lib/private/esplora-regtest/light/regtest")
              kill_log = server.succeed(f"python3 -c {shlex.quote(kill_during_compaction)}")

              retry(lambda _: server.succeed("systemctl show -P SubState esplora-regtest").strip() == "auto-restart")
              assert server.succeed("systemctl show -P Result esplora-regtest").strip() == "signal"
              assert server.succeed("systemctl show -P ExecMainStatus esplora-regtest").strip() == "9"
              restart_since = server.succeed("date +%s").strip()
              assert f'full-compaction sentinel \'F\' set in DB {{ db: RocksDB {{ path: "{txstore_db}" }} }}' in kill_log, kill_log
              if (
                  f'full-compaction sentinel \'F\' set in DB {{ db: RocksDB {{ path: "{history_db}" }} }}' not in kill_log
                  and "REST server running" not in kill_log
              ):
                  break
          else:
              raise AssertionError(f"SIGKILL landed after history sentinel on all attempts:\n{kill_log}")

          retry(
              lambda _: int(server.succeed("systemctl show -P NRestarts esplora-regtest").strip()) >= 1
              and server.succeed("systemctl show -P SubState esplora-regtest").strip() == "running"
          )
          server.wait_for_open_port(${toString port})
          retry(lambda _: answers("/blocks/tip/height") == str(target_height))
          restart_journal = server.succeed(f"journalctl -u esplora-regtest --since @{restart_since} -o cat")
          assert f"{target_height + 1} blocks were added" in restart_journal, restart_journal
          assert f'full-compaction sentinel \'F\' not found in DB {{ db: RocksDB {{ path: "{txstore_db}" }} }}' not in restart_journal, restart_journal
          assert f'full-compaction sentinel \'F\' not found in DB {{ db: RocksDB {{ path: "{history_db}" }} }}' in restart_journal, restart_journal
          assert f'full-compaction sentinel \'F\' set in DB {{ db: RocksDB {{ path: "{history_db}" }} }}' in restart_journal, restart_journal
          assert f'full-compaction sentinel \'F\' not found in DB {{ db: RocksDB {{ path: "{cache_db}" }} }}' in restart_journal, restart_journal
          assert f'full-compaction sentinel \'F\' set in DB {{ db: RocksDB {{ path: "{cache_db}" }} }}' in restart_journal, restart_journal
          assert get("/blocks/tip/hash") == target_tip
          assert get_json(f"/tx/{coinbase}")["vout"][0]["scriptpubkey"] == spk
          assert get_json(f"/tx/{last_coinbase}")["vout"][0]["scriptpubkey"] == spk
          page = get_json(f"/scripthash/{scripthash}/txs")
          assert len(page) == 25 and page[0]["txid"] == last_coinbase, page[:3]
    '';
}
