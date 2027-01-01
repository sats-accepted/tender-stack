# Spec: specs/ldk-server-fork.md: the LSP's node on regtest: it starts, follows bitcoind over its own RPC user, and keeps its seed and password to itself.
{ module }:
let
  password = "test-only-password";
in
{
  name = "ldk-server";

  nodes = {
    server =
      { pkgs, ... }:
      {
        imports = [ module ];
        services.tender-stack.ldk-server.regtest = {
          enable = true;
          alias = "lsp-regtest";
          lsps2 = {
            enable = true;
            openingFeePpm = 10000;
            minOpeningFeeMsat = 0;
            minPaymentSizeMsat = 1010102;
            maxPaymentSizeMsat = 250000000;
            overProvisioningPpm = 1000000;
          };
        };
        environment.systemPackages = [
          (pkgs.writers.writePython3Bin "run-in-pty" { } ''
            import os
            import pty
            import subprocess
            import sys

            master, slave = pty.openpty()
            proc = subprocess.Popen(
                sys.argv[1:],
                stdin=subprocess.DEVNULL,
                stdout=slave,
                stderr=slave,
                close_fds=True,
            )
            os.close(slave)
            buf = bytearray()
            while True:
                try:
                    chunk = os.read(master, 4096)
                except OSError:
                    break
                if not chunk:
                    break
                buf.extend(chunk)
            os.close(master)
            sys.stdout.buffer.write(buf)
            sys.exit(proc.wait(timeout=5))
          '')
          (pkgs.writers.writePython3Bin "hold-sqlite-lock" { } ''
            import os
            import signal
            import sqlite3
            import sys
            import time

            db_path, ready_path = sys.argv[1], sys.argv[2]
            conn = sqlite3.connect(db_path, isolation_level=None)
            conn.execute("PRAGMA locking_mode = EXCLUSIVE")
            conn.execute("BEGIN EXCLUSIVE")
            tmp_path = f"{ready_path}.tmp"
            with open(tmp_path, "w") as f:
                f.write(f"{os.getpid()}\n")
            os.replace(tmp_path, ready_path)

            stop = False


            def handle(_sig, _frame):
                global stop
                stop = True


            signal.signal(signal.SIGTERM, handle)
            signal.signal(signal.SIGINT, handle)
            while not stop:
                time.sleep(0.1)

            conn.execute("ROLLBACK")
            conn.close()
          '')
        ];
      };

    explicit = {
      imports = [ module ];
      services.tender-stack.ldk-server.regtest = {
        enable = true;
        alias = "lsp-regtest";
        rpc.passwordFile = "/etc/ldk-server-regtest-rpc-password";
        lsps2 = {
          enable = true;
          openingFeePpm = 10000;
          minOpeningFeeMsat = 0;
          minPaymentSizeMsat = 1010102;
          maxPaymentSizeMsat = 250000000;
          overProvisioningPpm = 1000000;
        };
      };
      environment.etc."ldk-server-regtest-rpc-password".text = password;
    };

    bare = {
      imports = [ module ];
      services.tender-stack.ldk-server.regtest.enable = true;
    };

    tls =
      { lib, pkgs, ... }:
      {
        imports = [ module ];
        services.tender-stack.ldk-server.regtest = {
          enable = true;
          grpc.tlsHosts = [
            "Lsp.Example.Test"
            "fd00::1"
          ];
        };
        specialisation = {
          extraSan.configuration.services.tender-stack.ldk-server.regtest.grpc.tlsHosts = lib.mkForce [
            "Lsp.Example.Test"
            "fd00::1"
            "extra.example.test"
          ];
          substringSan.configuration.services.tender-stack.ldk-server.regtest.grpc.tlsHosts = lib.mkForce [
            "Lsp.Example.Test"
            "fd00::1"
            "lsp.example"
          ];
        };
        environment.systemPackages = [ pkgs.openssl ];
      };
  };

  testScript =
    { nodes, ... }:
    let
      upstream = nodes.bare.services.tender-stack.internal.packages.ldk-server-upstream;
    in
    ''
      import json
      import re
      import tomllib

      unit = "ldk-server-regtest"
      cli = "ldk-server-cli-regtest"
      state = "/var/lib/ldk-server-regtest"
      pw_unit = "ldk-server-regtest-rpc-password"
      pw_file = "/var/lib/ldk-server-regtest-rpc-password/password"

      def best_block():
          return json.loads(server.succeed(f"{cli} get-node-info"))["current_best_block"]

      def mine(n):
          server.succeed(f"bitcoin-cli-regtest generatetodescriptor {n} 'raw(51)'")
          tip = json.loads(server.succeed("bitcoin-cli-regtest getblockchaininfo"))
          server.wait_until_succeeds(
              f"{cli} get-node-info | grep -q '\"block_hash\": \"{tip['bestblockhash']}\"'", timeout=120
          )
          assert best_block()["height"] == tip["blocks"], (best_block(), tip)

      start_all()
      server.wait_for_unit(f"{unit}.service")
      # Active once the gRPC listener is bound: READY=1 comes after it.
      assert server.succeed(f"systemctl show -P Type {unit}").strip() == "notify"

      with subtest("follows bitcoind over its own RPC user"):
          mine(101)
          users = server.succeed("journalctl -u bitcoind-regtest -o cat")
          assert "ThreadRPCServer incorrect password" not in users
          assert "not allowed to call method" not in users

      with subtest("the config holds the schedule and the splice settings"):
          pw = server.succeed(f"cat {pw_file}")
          assert re.fullmatch(r"[0-9a-f]{64}", pw), repr(pw)
          script = server.succeed(f"systemctl show -P ExecStart {unit}").split("path=")[1].split(" ")[0]
          path = server.succeed(f"grep -o '/nix/store/[^ ]*\\.toml' {script}").strip()
          config = tomllib.loads(server.succeed(f"cat {path}"))
          assert config["liquidity"]["lsps2_service"] == {
              "advertise_service": False,
              "channel_opening_fee_ppm": 10000,
              "min_channel_opening_fee_msat": 0,
              "min_payment_size_msat": 1010102,
              "max_payment_size_msat": 250000000,
              "channel_over_provisioning_ppm": 1000000,
              "min_channel_lifetime": 4320,
              "max_client_to_self_delay": 1440,
              "client_trusts_lsp": False,
              "disable_client_reserve": True,
              "inbound_splice_min_depth": 1,
              "existing_client_buys": "splice_or_fail",
          }, config["liquidity"]
          node = config["node"]
          assert node["enable_zero_fee_commitments"] is True, node
          assert node["announcement_addresses"] == [], node
          assert "rpc_password" not in config["bitcoind"], config["bitcoind"]
          assert pw not in server.succeed(f"cat {path}")

      with subtest("the seed and the password stay out of reach and out of the journal"):
          assert server.succeed(f"systemctl is-active {pw_unit}").strip() == "active"
          assert server.succeed(f"stat -c '%a' {pw_file}").strip() == "600"
          assert server.succeed(f"stat -L -c '%a' /var/lib/{pw_unit}").strip() == "700"
          assert server.succeed(f"stat -c '%a %U' {state}/keys_mnemonic").split() == ["600", unit]
          assert server.succeed(f"stat -c '%a %U' {state}/.tender-stack-state-guard").split() == ["600", unit]
          assert server.succeed(f"cat {state}/.tender-stack-state-guard") == "flavour=fork\ngeneration=6\n"
          assert server.succeed(f"stat -c '%a %U' {state}").split() == ["700", unit]
          words = server.succeed(f"cat {state}/keys_mnemonic").split()
          assert len(words) == 24, len(words)
          journal = server.succeed("journalctl -b -o cat")
          assert " ".join(words[:3]) not in journal
          assert pw not in journal
          server.succeed(f"journalctl -u {unit} -o cat | grep -F 'Generated new BIP39 mnemonic'")
          status, out = server.execute(f"runuser -u nobody -- cat {state}/keys_mnemonic 2>&1")
          assert status != 0 and "Permission denied" in out, out
          status, out = server.execute(f"runuser -u nobody -- cat {pw_file} 2>&1")
          assert status != 0 and "Permission denied" in out, out
          server.succeed(f"systemd-analyze security --no-pager --threshold=2 {pw_unit}.service")
          assert server.succeed(f"systemctl show -P LimitCORE {unit}").strip() == "0"

      with subtest("ldk-server-export-seed-regtest enforces root, non-TTY, and streams the seed"):
          status, out = server.execute("ldk-server-export-seed-regtest --help 2>&1")
          assert status == 2 and out.strip() == "ldk-server-export-seed-regtest: takes no arguments", (status, out)
          status, out = server.execute("runuser -u nobody -- ldk-server-export-seed-regtest 2>&1")
          assert status == 1 and out.strip() == "ldk-server-export-seed-regtest: run as root", (status, out)
          status, out = server.execute("timeout 10 run-in-pty ldk-server-export-seed-regtest 2>&1")
          assert status == 1 and out.replace("\r\n", "\n").strip() == "ldk-server-export-seed-regtest: refusing to write seed to a terminal; pipe to age/gpg or redirect with umask 077", (status, out)
          exported = server.succeed("ldk-server-export-seed-regtest | cat")
          assert len(exported.split()) == 24, len(exported.split())
          assert exported == server.succeed(f"cat {state}/keys_mnemonic")
          server.succeed("install -m 0600 -o root -g root /dev/null /tmp/root-only-canary && printf '%s\\n' 'root-secret-canary' > /tmp/root-only-canary")
          server.succeed(f"mv {state}/keys_mnemonic {state}/keys_mnemonic.orig")
          try:
              server.succeed(f"ln -s /tmp/root-only-canary {state}/keys_mnemonic")
              status, out = server.execute("set -o pipefail; ldk-server-export-seed-regtest 2>&1 | cat")
              assert status != 0 and "Permission denied" in out and "root-secret-canary" not in out, (status, out)
          finally:
              server.succeed(f"mv -f {state}/keys_mnemonic.orig {state}/keys_mnemonic && rm -f /tmp/root-only-canary")

      with subtest("ldk-server-cli-regtest runs as the node's user, for root or that user alone"):
          # The node's user cannot read a root-only file, so this fails only if root drops to it.
          server.succeed(f"install -m 0600 {state}/tls.crt /root/root-only.crt")
          status, out = server.execute(f"{cli} -t /root/root-only.crt get-node-info 2>&1")
          assert status != 0 and "Permission denied" in out, (status, out)
          assert "node_id" in json.loads(server.succeed(f"HOME=/tmp/evil {cli} get-node-info"))
          assert "node_id" in json.loads(server.succeed(f"runuser -u {unit} -- {cli} get-node-info"))
          status, out = server.execute(f"runuser -u nobody -- {cli} get-node-info 2>&1")
          assert status == 1 and out.strip() == f"{cli}: run as root or {unit}", (status, out)

      with subtest("P2P and gRPC on loopback alone"):
          pid = server.succeed(f"systemctl show -P MainPID {unit}").strip()
          for d in ["/run", "/dev/shm", "/dev/mqueue", "/dev/hugepages"]:
              if d == "/dev/hugepages" and server.execute(f"nsenter -t {pid} -m test -d {d}")[0] != 0:
                  continue
              status, out = server.execute(f"nsenter -t {pid} -m touch {d}/probe 2>&1")
              assert status != 0 and "Read-only file system" in out, (d, out)
          listeners = server.succeed(f"ss -Hltnp | grep 'pid={pid},' | awk '{{print $4}}'").split()
          assert sorted(listeners) == ["127.0.0.1:13536", "127.0.0.1:19735"], listeners
          # systemd-analyze scores exposure in tenths: fail on any regression.
          server.succeed(f"systemd-analyze security --no-pager --threshold=11 {unit}.service")

      with subtest("rides out a bitcoind restart"):
          pid = server.succeed(f"systemctl show -P MainPID {unit}").strip()
          server.succeed("systemctl restart bitcoind-regtest")
          server.wait_for_unit("bitcoind-regtest.service")
          mine(1)
          assert server.succeed(f"systemctl show -P MainPID {unit}").strip() == pid, "the node restarted"

      with subtest("generator is idempotent and empty password file regenerates cleanly"):
          old_pw = server.succeed(f"cat {pw_file}")
          server.succeed(f"systemctl stop {unit}")
          server.succeed(f"systemctl restart {pw_unit}")
          assert server.succeed(f"cat {pw_file}") == old_pw, "generator overwrote existing password"
          server.succeed(f": > {pw_file}")
          server.succeed(f"systemctl restart {pw_unit}")
          new_pw = server.succeed(f"cat {pw_file}")
          assert re.fullmatch(r"[0-9a-f]{64}", new_pw), repr(new_pw)
          assert new_pw != old_pw
          assert server.succeed(f"stat -c '%a' {pw_file}").strip() == "600"
          server.succeed("systemctl restart bitcoind-regtest")
          server.wait_for_unit("bitcoind-regtest.service")
          server.succeed(f"systemctl start {unit}")
          server.wait_for_unit(f"{unit}.service")
          mine(1)
          assert new_pw not in server.succeed("journalctl -b -o cat")

      with subtest("generator failure isolates bitcoind and blocks ldk-server"):
          server.succeed(f"systemctl stop {unit}")
          server.succeed(f"rm -f {pw_file} && mkdir {pw_file}")
          server.fail(f"systemctl restart {pw_unit}")
          assert server.execute(f"systemctl is-failed {pw_unit}")[1].strip() == "failed"
          server.succeed(f"journalctl -u {pw_unit} -o cat | grep -F 'is not a regular file'")
          server.succeed("systemctl restart bitcoind-regtest")
          server.wait_for_unit("bitcoind-regtest.service")
          server.succeed("bitcoin-cli-regtest getblockchaininfo")
          status, out = server.execute(f"systemctl start {unit} 2>&1")
          assert status != 0 and "A dependency job for ldk-server-regtest.service failed" in out, out
          server.succeed(f"rmdir {pw_file}")
          server.succeed(f"systemctl reset-failed {pw_unit}")
          server.succeed(f"systemctl start {pw_unit}")
          server.succeed("systemctl restart bitcoind-regtest")
          server.wait_for_unit("bitcoind-regtest.service")
          server.succeed(f"systemctl start {unit}")
          server.wait_for_unit(f"{unit}.service")
          mine(1)

      with subtest("refuses start under SQLite lock contention and recovers automatically"):
          node_id = json.loads(server.succeed(f"{cli} get-node-info"))["node_id"]
          db = f"{state}/regtest/ldk_node_data.sqlite"
          ready = "/tmp/sqlite-lock.ready"
          server.succeed(f"test -f {db}")
          server.succeed(f"systemctl stop {unit}")
          server.succeed(f"rm -f {ready} {ready}.tmp /tmp/sqlite-lock.log")
          server.succeed(
              f"runuser -u {unit} -- hold-sqlite-lock {db} {ready} </dev/null >/tmp/sqlite-lock.log 2>&1 &"
          )
          server.wait_until_succeeds(f"test -s {ready}", timeout=10)
          holder_pid = server.succeed(f"cat {ready}").strip()
          try:
              cursor = server.succeed(
                  f"journalctl -u {unit} -n 0 --show-cursor | sed -n 's/^-- cursor: //p'"
              ).strip()
              assert cursor, "empty journal cursor"
              server.fail(f"systemctl start {unit}")
              assert server.succeed(f"systemctl show -P ExecMainStatus {unit}").strip() == "255"
              assert server.succeed(f"systemctl show -P SubState {unit}").strip() == "auto-restart"
              lock_journal = server.succeed(
                  f"journalctl -u {unit} --after-cursor='{cursor}' -o cat"
              )
              assert "database is locked (code 5)" in lock_journal, lock_journal
              assert "Failed to build LDK Node: Failed to setup KVStore." in lock_journal, lock_journal
          finally:
              server.execute(f"kill -TERM {holder_pid}")
              server.wait_until_succeeds(f"! kill -0 {holder_pid} 2>/dev/null", timeout=10)
              server.succeed(f"rm -f {ready} /tmp/sqlite-lock.log")
          server.wait_until_succeeds(f"systemctl is-active {unit}", timeout=60)
          recovered = json.loads(server.succeed(f"{cli} get-node-info"))
          assert recovered["node_id"] == node_id, (recovered, node_id)

      with subtest("explicit passwordFile: no password, no start"):
          explicit.wait_for_unit(f"{unit}.service")
          assert explicit.succeed(f"systemctl show -P LoadState {pw_unit}.service").strip() == "not-found"
          explicit.succeed("mv /etc/ldk-server-regtest-rpc-password /etc/password.aside")
          miss_cursor = explicit.succeed(
              f"journalctl -u {unit} -n 0 --show-cursor | sed -n 's/^-- cursor: //p'"
          ).strip()
          assert miss_cursor, "empty journal cursor"
          explicit.fail(f"systemctl restart {unit}")
          explicit.succeed(
              f"journalctl -u {unit} --after-cursor='{miss_cursor}' -o cat | grep -F 'status=243/CREDENTIALS'"
          )
          explicit.succeed(
              f"journalctl -u {unit} --after-cursor='{miss_cursor}' -o cat | grep -F 'Failed to set up credentials'"
          )
          explicit.succeed("mv /etc/password.aside /etc/ldk-server-regtest-rpc-password")
          explicit.succeed(f"systemctl restart {unit}")
          explicit.wait_for_unit(f"{unit}.service")

      with subtest("bare enable defaults to upstream without LSPS2"):
          bare.wait_for_unit(f"{unit}.service")
          script = bare.succeed(f"systemctl show -P ExecStart {unit}").split("path=")[1].split(" ")[0]
          start = bare.succeed(f"cat {script}")
          assert "exec ${upstream}/bin/ldk-server /nix/store/" in start, start
          path = bare.succeed(f"grep -o '/nix/store/[^ ]*\\.toml' {script}").strip()
          config = tomllib.loads(bare.succeed(f"cat {path}"))
          assert "liquidity" not in config, config
          info = json.loads(bare.succeed(f"{cli} get-node-info"))
          assert "node_id" in info, info
          assert bare.succeed(f"stat -c '%a %U' {state}/.tender-stack-state-guard").split() == ["600", unit]
          assert bare.succeed(f"cat {state}/.tender-stack-state-guard") == "flavour=upstream\ngeneration=0\n"

      with subtest("grpc.tlsHosts generates SANs and guards whole-token mismatches"):
          tls.wait_for_unit(f"{unit}.service")
          extra_san = tls.succeed("readlink -f /run/current-system/specialisation/extraSan").strip()
          sub_san = tls.succeed("readlink -f /run/current-system/specialisation/substringSan").strip()
          sans = tls.succeed(f"openssl x509 -in {state}/tls.crt -noout -ext subjectAltName")
          assert "DNS:Lsp.Example.Test" in sans, sans
          assert "IP Address:FD00:0:0:0:0:0:0:1" in sans, sans
          json.loads(tls.succeed(f"{cli} get-node-info"))

          tls.fail(f"{extra_san}/bin/switch-to-configuration test")
          journal = tls.succeed(f"journalctl -u {unit} -o cat")
          assert "extra.example.test" in journal, journal
          assert f"{state}/tls.crt" in journal and f"{state}/tls.key" in journal, journal

          tls.fail(f"{sub_san}/bin/switch-to-configuration test")
          journal = tls.succeed(f"journalctl -u {unit} -o cat")
          assert "missing configured SAN(s): lsp.example" in journal, journal

          tls.succeed(f"systemctl stop {unit}")
          tls.succeed(f"rm -f {state}/tls.crt {state}/tls.key")
          tls.succeed(f"systemctl reset-failed {unit}")
          tls.succeed(f"systemctl start {unit}")
          tls.wait_for_unit(f"{unit}.service")
          sans = tls.succeed(f"openssl x509 -in {state}/tls.crt -noout -ext subjectAltName")
          assert "DNS:lsp.example" in sans, sans
          assert "DNS:Lsp.Example.Test" in sans, sans
          assert "IP Address:FD00:0:0:0:0:0:0:1" in sans, sans
          json.loads(tls.succeed(f"{cli} get-node-info"))
    '';
}
