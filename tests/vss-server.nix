# Spec: specs/architecture.md: VSS per-network coexistence, request-body limit, hardening, and live-switch migration.
{ module }:
let
  # Upstream's ping test bodies (.github/workflows/ping-tests.yml:60,64 at 406370659b56), and the same for k2 and k3:
  # put k = "kvv" in store "storeId", unconditionally (version -1), then get k.
  put1 = "0A0773746F726549641A150A026B3110FFFFFFFFFFFFFFFFFF011A046B317631";
  get1 = "0A0773746F7265496412026B31";
  stored1 = "120c0a026b3110011a046b317631";
  put2 = "0A0773746F726549641A150A026B3210FFFFFFFFFFFFFFFFFF011A046B327632";
  get2 = "0A0773746F7265496412026B32";
  stored2 = "120c0a026b3210011a046b327632";
  put3 = "0A0773746F726549641A150A026B3310FFFFFFFFFFFFFFFFFF011A046B337633";
  get3 = "0A0773746F7265496412026B33";
  stored3 = "120c0a026b3310011a046b337633";
  alice = "0100000000000000000000000000000000000000000000000000000000000000";

  vssCall =
    pkgs:
    pkgs.writers.writePython3Bin "vss-call" {
      libraries = [ pkgs.python3Packages.coincurve ];
    } (builtins.readFile ./vss-call.py);
in
{
  name = "vss-server";

  nodes = {
    server =
      { config, pkgs, ... }:
      {
        imports = [ module ];
        services.tender-stack.vss-server = {
          regtest.enable = true;
          mainnet = {
            enable = true;
            acknowledgeNoBackup = true;
            maxRequestBodySize = 1024;
          };
        };
        services.resolved.enable = true;
        environment.systemPackages = [
          pkgs.curl
          (vssCall pkgs)
        ]
        ++ config.systemd.services.vss-regtest-postgresql.path;
      };

    migrate =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        postgresql = pkgs.postgresql_18;
        legacyStateDir = "/var/lib/vss-postgresql";
        legacyDataDir = "${legacyStateDir}/${postgresql.psqlSchema}";
        legacySocketDir = "/run/vss-postgresql";
        legacyInit = pkgs.writeShellScript "vss-postgresql-legacy-init" ''
          set -euo pipefail
          [ -e ${legacyDataDir}/PG_VERSION ] && exit 0
          initdb --pgdata=${legacyDataDir} --auth-local=peer --auth-host=reject \
            --encoding=UTF8 --locale=C --wal-segsize=1 --no-instructions
        '';
        legacyEnsure = pkgs.writeShellScript "vss-postgresql-legacy-ensure" ''
          psql --host=${legacySocketDir} --dbname=postgres --no-psqlrc --set=ON_ERROR_STOP=1 <<'SQL'
          SELECT 'CREATE ROLE "vss" LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'vss') \gexec
          SELECT 'CREATE DATABASE "vss" OWNER "vss"' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'vss') \gexec
          SQL
        '';
      in
      {
        imports = [ module ];

        options.stackTest.legacyVss = lib.mkOption {
          type = lib.types.bool;
          default = true;
        };

        config = lib.mkMerge [
          {
            environment.systemPackages = [
              pkgs.curl
              pkgs.iproute2
              (vssCall pkgs)
            ];
            specialisation = {
              migrated.configuration = {
                stackTest.legacyVss = lib.mkForce false;
                services.tender-stack.vss-server.regtest = {
                  enable = true;
                  port = 8080;
                  backup = {
                    enable = true;
                    directory = "/var/backups/vss-regtest";
                  };
                };
              };
              migratedMulti.configuration = {
                stackTest.legacyVss = lib.mkForce false;
                services.tender-stack.vss-server = {
                  testnet4 = {
                    enable = true;
                    backup = {
                      enable = true;
                      directory = "/var/backups/vss-testnet4";
                    };
                  };
                  signet = {
                    enable = true;
                    backup = {
                      enable = true;
                      directory = "/var/backups/vss-signet";
                    };
                  };
                };
              };
            };
          }
          (lib.mkIf config.stackTest.legacyVss {
            users = {
              users = lib.genAttrs [ "vss" "vss-postgresql" ] (name: {
                isSystemUser = true;
                group = name;
              });
              groups = lib.genAttrs [ "vss" "vss-postgresql" ] (_: { });
            };
            systemd.services = {
              vss-postgresql = {
                description = "Legacy singleton PostgreSQL for vss-server";
                path = [ postgresql ];
                serviceConfig = {
                  User = "vss-postgresql";
                  StateDirectory = "vss-postgresql";
                  StateDirectoryMode = "0700";
                  RuntimeDirectory = "vss-postgresql";
                  RuntimeDirectoryMode = "0755";
                  Type = "notify";
                  KillSignal = "SIGINT";
                  KillMode = "mixed";
                  ExecStartPre = legacyInit;
                  ExecStart = "${postgresql}/bin/postgres -D ${legacyDataDir} -c listen_addresses= -c unix_socket_directories=${legacySocketDir} -c dynamic_shared_memory_type=sysv";
                  ExecStartPost = legacyEnsure;
                };
              };
              vss-server = {
                description = "Legacy singleton vss-server";
                wantedBy = [ "multi-user.target" ];
                wants = [ "vss-postgresql.service" ];
                after = [ "vss-postgresql.service" ];
                environment = {
                  VSS_BIND_ADDRESS = "127.0.0.1:8080";
                  VSS_PSQL_USERNAME = "vss";
                  VSS_PSQL_PASSWORD = "";
                  VSS_PSQL_ADDRESS = builtins.replaceStrings [ "%" ] [ "%%" ] (lib.escapeURL legacySocketDir);
                  VSS_PSQL_DEFAULT_DB = "vss";
                  VSS_PSQL_VSS_DB = "vss";
                  VSS_LOG_LEVEL = "info";
                  VSS_LOG_FILE = "/dev/null";
                };
                serviceConfig = {
                  User = "vss";
                  ExecStart = "${config.services.tender-stack.internal.packages.vss-server}/bin/vss-server";
                };
              };
            };
          })
        ];
      };
  };

  testScript = ''
    def encode_varint(n):
        out = bytearray()
        while n >= 0x80:
            out.append((n & 0x7F) | 0x80)
            n >>= 7
        out.append(n)
        return bytes(out)

    def put_body(store_id, key, value):
        kv = (
            b"\x0a" + encode_varint(len(key)) + key
            + b"\x10\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01"
            + b"\x1a" + encode_varint(len(value)) + value
        )
        return (
            b"\x0a" + encode_varint(len(store_id)) + store_id
            + b"\x1a" + encode_varint(len(kv)) + kv
        ).hex()

    def call(machine, port, path, body):
        status, _, response = machine.succeed(
            f"vss-call http://127.0.0.1:{port}/vss/{path} ${alice} {body}"
        ).strip().partition(" ")
        return int(status), response

    start_all()

    with subtest("per-network coexistence and isolated databases"):
        for net, port in [("regtest", 18080), ("mainnet", 8080)]:
            server.wait_for_unit(f"vss-server-{net}.service")
            server.wait_for_open_port(port)
            server.succeed(f"curl -f http://127.0.0.1:{port}/metrics")
            status = server.succeed(
                f"curl -s -o /dev/null -w '%{{http_code}}' -X POST http://127.0.0.1:{port}/vss/getObject"
            )
            assert status == "401", f"{net} unsigned getObject answered {status}"
            server.succeed(
                f"journalctl -u vss-server-{net} | grep -q 'Connected to PostgreSQL plaintext backend, database vss_{net}'"
            )
            tables = server.succeed(
                f"runuser -u vss-{net}-postgresql -- psql --host=/run/vss-{net}-postgresql "
                f"--dbname=vss_{net} --tuples-only --no-align "
                f"--command='SELECT tableowner FROM pg_tables WHERE tablename = $$vss_db$$'"
            )
            assert tables.strip() == f"vss-{net}", f"{net} vss_db owner: {tables!r}"
            listeners = server.succeed(
                f"nsenter -t \"$(systemctl show -P MainPID vss-{net}-postgresql)\" -n ss -Hltn"
            )
            assert listeners == "", f"{net} PostgreSQL listens on TCP: {listeners!r}"

        assert call(server, 8080, "putObjects", "${put1}")[0] == 200
        assert call(server, 8080, "getObject", "${get1}") == (200, "${stored1}")
        assert call(server, 18080, "getObject", "${get1}")[0] == 404

    with subtest("psql-vss-<network> reads and writes as the network's role"):
        query = "--tuples-only --no-align --command='SELECT current_user, current_database()'"
        for net in ["regtest", "mainnet"]:
            out = server.succeed(f"HOME=/tmp/evil PGUSER=bogus PGDATABASE=bogus psql-vss-{net} {query}")
            assert out.strip() == f"vss-{net}|vss_{net}", (net, out)
            out = server.succeed(f"runuser -u vss-{net} -- psql-vss-{net} {query}")
            assert out.strip() == f"vss-{net}|vss_{net}", (net, out)
            status, out = server.execute(f"runuser -u nobody -- psql-vss-{net} {query} 2>&1")
            assert status == 2 and 'role "nobody" does not exist' in out, (net, status, out)
        server.succeed("psql-vss-regtest --set=ON_ERROR_STOP=1 --command='CREATE TABLE probe (i int); INSERT INTO probe VALUES (1); DROP TABLE probe'")

    with subtest("authenticated maxRequestBodySize returns 413"):
        big_put = put_body(b"storeId", b"kbig", b"x" * 1100)
        status, body = call(server, 8080, "putObjects", big_put)
        assert status == 413, f"mainnet oversized putObjects answered {status}: {body}"
        assert bytes.fromhex(body) == b"Request body too large", bytes.fromhex(body)
        assert call(server, 18080, "putObjects", big_put)[0] == 200

    with subtest("hardening, resolver masking, command-line overrides, and version guard"):
        for unit in ["vss-server-regtest", "vss-regtest-postgresql"]:
            assert server.succeed(f"systemctl show -P LimitCORE {unit}").strip() == "0", unit
            pid = server.succeed(f"systemctl show -P MainPID {unit}").strip()
            for d in ["/run", "/dev/shm", "/dev/mqueue", "/dev/hugepages"]:
                if d == "/dev/hugepages" and server.execute(f"nsenter -t {pid} -m test -d {d}")[0] != 0:
                    continue
                status, out = server.execute(f"nsenter -t {pid} -m touch {d}/probe 2>&1")
                assert status != 0 and "Read-only file system" in out, (unit, d, out)
            for p in ["/run/nscd", "/run/systemd/resolve", "/run/dbus"]:
                assert server.succeed(f"nsenter -t {pid} -m stat -c %a {p}").strip() == "0", (unit, p)
                assert server.succeed(f"nsenter -t {pid} -m ls -A {p}").strip() == "", (unit, p)
            if unit == "vss-server-regtest":
                status, out = server.execute(f"nsenter -t {pid} -m runuser -u vss-regtest -- ls /run/nscd 2>&1")
                assert status != 0 and "Permission denied" in out, (unit, out)

        server.wait_for_unit("systemd-resolved.service")
        server.wait_for_unit("nscd.service")
        assert server.succeed("stat -c '%U:%G' /run/systemd/resolve").strip() == "systemd-resolve:systemd-resolve"
        vss_pid = server.succeed("systemctl show -P MainPID vss-server-regtest").strip()
        server.succeed("systemctl restart nscd")
        server.succeed("systemd-tmpfiles --create")
        assert server.succeed("stat -c '%U:%G' /run/systemd/resolve").strip() == "systemd-resolve:systemd-resolve"
        server.succeed("systemctl restart systemd-resolved")
        for p in ["/run/nscd", "/run/systemd/resolve"]:
            assert server.succeed(f"nsenter -t {vss_pid} -m stat -c %a {p}").strip() == "0", p
            assert server.succeed(f"nsenter -t {vss_pid} -m ls -A {p}").strip() == "", p
        server.succeed("systemctl restart vss-server-regtest")
        server.wait_for_open_port(18080)
        server.succeed("curl -f http://127.0.0.1:18080/metrics")
        new_vss_pid = server.succeed("systemctl show -P MainPID vss-server-regtest").strip()
        for p in ["/run/nscd", "/run/systemd/resolve"]:
            assert server.succeed(f"nsenter -t {new_vss_pid} -m stat -c %a {p}").strip() == "0", p
            assert server.succeed(f"nsenter -t {new_vss_pid} -m ls -A {p}").strip() == "", p

        psql = "runuser -u vss-regtest-postgresql -- psql --host=/run/vss-regtest-postgresql --dbname=vss_regtest --tuples-only --no-align"
        server.succeed(
            "printf '%s\\n' "
            "'dynamic_shared_memory_type = posix' "
            "'fsync = off' "
            "'synchronous_commit = off' "
            "'full_page_writes = off' "
            ">> /var/lib/vss-regtest-postgresql/*/postgresql.conf"
        )
        for setting in ["fsync", "synchronous_commit", "full_page_writes"]:
            server.succeed(f"{psql} --command='ALTER SYSTEM SET {setting} = off'")
        server.succeed("systemctl restart vss-regtest-postgresql")
        assert server.succeed(f"{psql} --command='SHOW dynamic_shared_memory_type'").strip() == "sysv"
        for setting in ["fsync", "synchronous_commit", "full_page_writes"]:
            assert server.succeed(f"{psql} --command='SHOW {setting}'").strip() == "on", setting
            assert (
                server.succeed(
                    f"{psql} --command=\"SELECT source FROM pg_settings WHERE name = '{setting}'\""
                ).strip()
                == "command line"
            ), setting

        server.succeed("systemctl stop vss-server-regtest vss-regtest-postgresql")
        cluster = server.succeed("ls /var/lib/vss-regtest-postgresql").strip()
        server.succeed(f"mv /var/lib/vss-regtest-postgresql/{cluster} /var/lib/vss-regtest-postgresql/older")
        server.succeed("systemctl start --no-block vss-regtest-postgresql")
        server.wait_until_succeeds("systemctl is-failed vss-regtest-postgresql", timeout=90)
        server.succeed("journalctl -u vss-regtest-postgresql | grep -q 'older/PG_VERSION holds a cluster'")
        assert server.succeed("ls /var/lib/vss-regtest-postgresql").split() == ["older"], "a new cluster appeared"
        server.succeed(f"mv /var/lib/vss-regtest-postgresql/older /var/lib/vss-regtest-postgresql/{cluster}")
        server.succeed("systemctl reset-failed vss-regtest-postgresql")
        server.succeed("systemctl start vss-server-regtest")
        server.wait_for_open_port(18080)

        # systemd-analyze scores exposure in tenths: fail on any regression.
        for net in ["regtest", "mainnet"]:
            server.succeed(f"systemd-analyze security --no-pager --threshold=11 vss-server-{net}.service")
            server.succeed(f"systemd-analyze security --no-pager --threshold=5 vss-{net}-postgresql.service")

        # DynamicUser UID lookup on NixOS routes through /run/nscd (specs/upstream-evidence.md).
        pg_bin = server.succeed("dirname \"$(readlink -f \"/proc/$(systemctl show -P MainPID vss-regtest-postgresql)/exe\")\"").strip()
        dyn_base = (
            "systemd-run --wait --pipe --collect "
            "-p DynamicUser=yes "
            "-p PrivateNetwork=true -p IPAddressDeny=any -p RestrictAddressFamilies=AF_UNIX "
            "-p CapabilityBoundingSet= -p LimitCORE=0 -p LockPersonality=true "
            "-p MemoryDenyWriteExecute=true -p NoNewPrivileges=true "
            "-p PrivateDevices=true -p PrivateIPC=true -p PrivateTmp=true "
            "-p ProcSubset=pid -p ProtectClock=true -p ProtectControlGroups=true "
            "-p ProtectHome=true -p ProtectHostname=true -p ProtectKernelLogs=true "
            "-p ProtectKernelModules=true -p ProtectKernelTunables=true "
            "-p ProtectProc=invisible -p ProtectSystem=strict "
            "-p 'ReadOnlyPaths=/run /dev /dev/mqueue' "
            "-p RemoveIPC=true -p RestrictNamespaces=true "
            "-p RestrictRealtime=true -p RestrictSUIDSGID=true "
            "-p SystemCallArchitectures=native "
            "-p 'SystemCallFilter=@system-service' "
            "-p 'SystemCallFilter=~@privileged' "
            "-p 'SystemCallFilter=~@keyring kcmp mbind move_pages name_to_handle_at process_vm_readv process_vm_writev userfaultfd' "
            "-p UMask=0077 "
        )
        rc, masked_out = server.execute(
            f"{dyn_base} -p StateDirectory=vss-dyn-masked "
            f"-p 'InaccessiblePaths=/run/nscd /run/systemd/resolve /run/dbus' "
            f"{pg_bin}/initdb --pgdata=/var/lib/vss-dyn-masked/18 "
            f"--auth-local=peer --auth-host=reject --encoding=UTF8 --locale=C --wal-segsize=1 --no-instructions 2>&1"
        )
        assert rc != 0 and "could not look up effective user ID" in masked_out and "user does not exist" in masked_out, (rc, masked_out)

        server.succeed(
            f"{dyn_base} -p StateDirectory=vss-dyn-nscd "
            f"-p 'InaccessiblePaths=/run/systemd/resolve /run/dbus' "
            f"{pg_bin}/initdb --pgdata=/var/lib/vss-dyn-nscd/18 "
            f"--auth-local=peer --auth-host=reject --encoding=UTF8 --locale=C --wal-segsize=1 --no-instructions"
        )

        server.succeed("systemctl stop nscd.service")
        try:
            rc, nonscd_out = server.execute(
                f"{dyn_base} -p StateDirectory=vss-dyn-nonscd "
                f"-p 'InaccessiblePaths=/run/systemd/resolve /run/dbus' "
                f"{pg_bin}/initdb --pgdata=/var/lib/vss-dyn-nonscd/18 "
                f"--auth-local=peer --auth-host=reject --encoding=UTF8 --locale=C --wal-segsize=1 --no-instructions 2>&1"
            )
            assert rc != 0 and "could not look up effective user ID" in nonscd_out and "user does not exist" in nonscd_out, (rc, nonscd_out)
        finally:
            server.succeed("systemctl start nscd.service")
            server.succeed("rm -rf /var/lib/vss-dyn-masked /var/lib/vss-dyn-nscd /var/lib/vss-dyn-nonscd /var/lib/private/vss-dyn-masked /var/lib/private/vss-dyn-nscd /var/lib/private/vss-dyn-nonscd")

    with subtest("legacy singleton live-switch migration and recovery paths"):
        import json

        migrate.wait_for_unit("vss-server.service")
        migrate.wait_for_open_port(8080)
        assert call(migrate, 8080, "putObjects", "${put1}")[0] == 200
        assert call(migrate, 8080, "getObject", "${get1}") == (200, "${stored1}")

        migrate.succeed("install -d -m 0700 -o vss-postgresql -g vss-postgresql /var/backups/vss-legacy")
        migrate.succeed("touch /var/backups/vss-legacy/marker")
        orig_owner = migrate.succeed("stat -c '%u:%g' /var/backups/vss-legacy").strip()

        def dump_legacy():
            migrate.succeed(
                "PG_BIN=$(dirname \"$(readlink -f \"/proc/$(systemctl show -P MainPID vss-postgresql)/exe\")\") && "
                "(umask 077; runuser -u vss-postgresql -- \"$PG_BIN/pg_dump\" --host=/run/vss-postgresql "
                "--dbname=vss --no-owner --no-privileges > /root/vss-migration.sql)"
            )
            assert migrate.succeed("stat -c %a /root/vss-migration.sql").strip() == "600"

        def restore_net(net):
            migrate.succeed(
                f"PG_BIN=$(dirname \"$(readlink -f \"/proc/$(systemctl show -P MainPID vss-{net}-postgresql)/exe\")\") && "
                f"runuser -u vss-{net} -- \"$PG_BIN/psql\" --host=/run/vss-{net}-postgresql "
                f"--dbname=vss_{net} --single-transaction --set=ON_ERROR_STOP=1 < /root/vss-migration.sql"
            )

        def backup_info(net):
            return json.loads(
                migrate.succeed(
                    f"runuser -u vss-{net}-postgresql -- "
                    f"/run/current-system/sw/bin/pgbackrest-vss-{net}-postgresql info --output=json"
                )
            )[0]

        # VSS migration (specs/architecture.md), steps 1 and 2
        migrate.succeed("systemctl stop vss-server.service")
        dump_legacy()

        # VSS migration recovery (specs/architecture.md): legacy vss-server restarted before step 4
        migrate.succeed("systemctl start vss-server.service")
        migrate.wait_for_open_port(8080)
        assert call(migrate, 8080, "putObjects", "${put2}")[0] == 200
        assert call(migrate, 8080, "getObject", "${get2}") == (200, "${stored2}")
        migrate.succeed("systemctl stop vss-server.service")
        dump_legacy()

        # VSS migration (specs/architecture.md), step 3
        migrate.succeed("systemctl stop vss-postgresql.service")

        # VSS migration (specs/architecture.md), step 4
        rc, out = migrate.execute("/run/booted-system/specialisation/migrated/bin/switch-to-configuration test")
        assert rc != 0, f"switch succeeded despite legacy cluster: {out}"
        migrate.succeed("journalctl -u vss-regtest-postgresql | grep -q '/var/lib/vss-postgresql'")
        migrate.succeed("journalctl -u vss-regtest-postgresql | grep -q 'specs/architecture.md'")
        migrate.fail("test -e /var/lib/vss-regtest-postgresql/18/PG_VERSION")
        migrate.fail("test -e /var/backups/vss-regtest")
        assert migrate.succeed("stat -c '%u:%g' /var/backups/vss-legacy").strip() == orig_owner
        migrate.succeed("test -e /var/backups/vss-legacy/marker")
        assert migrate.succeed("ss -Hltn 'sport = :8080'").strip() == ""

        # VSS migration (specs/architecture.md), step 5
        migrate.succeed(
            "systemctl stop vss-server-regtest.service vss-regtest-postgresql.service && "
            "mv /var/lib/vss-postgresql /root/vss-postgresql.pre-network.bak && "
            "systemctl reset-failed vss-regtest-postgresql.service vss-server-regtest.service && "
            "systemctl start vss-regtest-postgresql.service"
        )

        # VSS migration recovery (specs/architecture.md): interrupted between step 5 and step 6
        migrate.succeed("systemctl start vss-server-regtest.service")
        migrate.wait_for_open_port(8080)
        assert call(migrate, 8080, "getObject", "${get1}")[0] == 404
        empty_tbl = migrate.succeed(
            "runuser -u vss-regtest-postgresql -- "
            "$(dirname \"$(readlink -f \"/proc/$(systemctl show -P MainPID vss-regtest-postgresql)/exe\")\")/psql "
            "--host=/run/vss-regtest-postgresql --dbname=vss_regtest --tuples-only --no-align "
            "--command=\"SELECT tablename FROM pg_tables WHERE tablename = 'vss_db'\""
        )
        assert empty_tbl.strip() == "vss_db", empty_tbl
        migrate.succeed("systemctl start vss-regtest-postgresql-backup-check.service")
        stale_info = backup_info("regtest")
        assert stale_info["status"]["code"] == 0 and [b["type"] for b in stale_info["backup"]] == ["full"], stale_info

        migrate.succeed(
            "systemctl stop vss-server-regtest.service vss-regtest-postgresql.service "
            "vss-regtest-postgresql-backup.timer vss-regtest-postgresql-backup-check.timer && "
            "rm -rf /var/lib/vss-regtest-postgresql && "
            "install -d -m 0700 /root/vss-regtest-empty-backup.bak && "
            "find /var/backups/vss-regtest -mindepth 1 -maxdepth 1 -exec mv -t /root/vss-regtest-empty-backup.bak -- {} +"
        )
        assert migrate.succeed("ls -A /var/backups/vss-regtest").strip() == ""
        assert migrate.succeed("stat -c '%u:%g' /var/backups/vss-legacy").strip() == orig_owner
        migrate.succeed("test -e /var/backups/vss-legacy/marker")

        # VSS migration (specs/architecture.md), steps 5 to 7 after recovery
        migrate.succeed(
            "systemctl reset-failed vss-regtest-postgresql.service vss-server-regtest.service && "
            "systemctl start vss-regtest-postgresql.service"
        )
        restore_net("regtest")

        migrate.succeed(
            "systemctl start vss-server-regtest.service "
            "vss-regtest-postgresql-backup.timer vss-regtest-postgresql-backup-check.timer"
        )
        migrate.wait_for_open_port(8080)
        assert call(migrate, 8080, "getObject", "${get1}") == (200, "${stored1}")
        assert call(migrate, 8080, "getObject", "${get2}") == (200, "${stored2}")
        migrate.succeed("systemctl start vss-regtest-postgresql-backup-check.service")
        regtest_info = backup_info("regtest")
        assert regtest_info["status"]["code"] == 0 and [b["type"] for b in regtest_info["backup"]] == ["full"], regtest_info

        # `check` connects by peer auth, so it passes only if root drops to the cluster's user;
        # the inherited repository path would win over the config's.
        migrate.succeed("PGBACKREST_REPO1_PATH=/tmp/evil pgbackrest-vss-regtest-postgresql check")
        assert migrate.succeed("stat -c '%u:%g' /var/backups/vss-legacy").strip() == orig_owner
        migrate.succeed("test -e /var/backups/vss-legacy/marker")

    with subtest("multi-network migration from shared legacy cluster"):
        migrate.succeed(
            "systemctl stop vss-server-regtest.service vss-regtest-postgresql.service "
            "vss-regtest-postgresql-backup.timer vss-regtest-postgresql-backup-check.timer && "
            "mv /root/vss-postgresql.pre-network.bak /var/lib/vss-postgresql"
        )

        # VSS migration recovery (specs/architecture.md): multiple networks sharing one legacy cluster
        rc, out = migrate.execute("/run/booted-system/specialisation/migratedMulti/bin/switch-to-configuration test")
        assert rc != 0, f"multi-network switch succeeded despite legacy cluster: {out}"
        for net, port in [("testnet4", 48080), ("signet", 58080)]:
            migrate.succeed(f"journalctl -u vss-{net}-postgresql | grep -q '/var/lib/vss-postgresql'")
            migrate.succeed(f"journalctl -u vss-{net}-postgresql | grep -q 'specs/architecture.md'")
            migrate.fail(f"test -e /var/lib/vss-{net}-postgresql/18/PG_VERSION")
            migrate.fail(f"test -e /var/backups/vss-{net}")
            assert migrate.succeed(f"ss -Hltn 'sport = :{port}'").strip() == ""

        migrate.succeed(
            "systemctl stop vss-server-testnet4.service vss-testnet4-postgresql.service "
            "vss-testnet4-postgresql-backup.timer vss-testnet4-postgresql-backup-check.timer "
            "vss-server-signet.service vss-signet-postgresql.service "
            "vss-signet-postgresql-backup.timer vss-signet-postgresql-backup-check.timer && "
            "mv /var/lib/vss-postgresql /root/vss-postgresql.multi.bak"
        )
        for net in ["testnet4", "signet"]:
            migrate.succeed(
                f"systemctl reset-failed vss-{net}-postgresql.service vss-server-{net}.service && "
                f"systemctl start vss-{net}-postgresql.service"
            )
            restore_net(net)

        for net in ["testnet4", "signet"]:
            assert migrate.succeed(f"systemctl is-active vss-server-{net}.service || true").strip() == "inactive", net

        for net, port in [("testnet4", 48080), ("signet", 58080)]:
            migrate.succeed(
                f"systemctl start vss-server-{net}.service "
                f"vss-{net}-postgresql-backup.timer vss-{net}-postgresql-backup-check.timer"
            )
            migrate.wait_for_open_port(port)
            assert call(migrate, port, "getObject", "${get1}") == (200, "${stored1}")
            assert call(migrate, port, "getObject", "${get2}") == (200, "${stored2}")
            migrate.succeed(f"systemctl start vss-{net}-postgresql-backup-check.service")
            net_info = backup_info(net)
            assert net_info["status"]["code"] == 0 and [b["type"] for b in net_info["backup"]] == ["full"], (net, net_info)

        assert call(migrate, 48080, "putObjects", "${put3}")[0] == 200
        assert call(migrate, 48080, "getObject", "${get3}") == (200, "${stored3}")
        assert call(migrate, 58080, "getObject", "${get3}")[0] == 404
        assert migrate.succeed("stat -c '%u:%g' /var/backups/vss-legacy").strip() == orig_owner
        migrate.succeed("test -e /var/backups/vss-legacy/marker")
  '';
}
