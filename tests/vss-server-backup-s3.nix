# Spec: specs/architecture.md: VSS with encrypted pgBackRest backups to a local TLS S3 gateway (versitygw) under a non-default prefix.
{ module }:
let
  put1 = "0A0773746F726549641A150A026B3110FFFFFFFFFFFFFFFFFF011A046B317631";
  get1 = "0A0773746F7265496412026B31";
  stored1 = "120c0a026b3110011a046b317631";
  put2 = "0A0773746F726549641A150A026B3210FFFFFFFFFFFFFFFFFF011A046B327632";
  get2 = "0A0773746F7265496412026B32";
  stored2 = "120c0a026b3210011a046b327632";
  alice = "0100000000000000000000000000000000000000000000000000000000000000";

  passSentinel = "s3-cipher-sentinel-4242";
  keySentinel = "s3-access-sentinel-5353";
  secretSentinel = "s3-secret-sentinel-6464";

  passFile = "/run/secrets/vss-s3-pass";
  keyFile = "/run/secrets/vss-s3-key";
  secretKeyFile = "/run/secrets/vss-s3-secret";
  caCertFile = "/etc/vss-s3-ca.crt";
  s3Host = "s3.example.test";
  bucket = "vss-backups";
  prefix = "/lsp-vss";
  gwRoot = "/var/lib/versitygw";
in
{
  name = "vss-server-backup-s3";

  nodes.s3 =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    {
      imports = [ module ];

      services = {
        dnsmasq = {
          enable = true;
          resolveLocalQueries = false;
          settings = {
            listen-address = "127.0.0.1";
            bind-interfaces = true;
            no-resolv = true;
            no-hosts = true;
            address = [ "/${s3Host}/127.0.0.1" ];
          };
        };

        resolved = {
          enable = true;
          settings.Resolve.DNSSEC = "false";
        };

        tender-stack.vss-server.regtest = {
          enable = true;
          backup = {
            enable = true;
            type = "s3";
            archiveTimeout = 10;
            encryption = {
              enable = true;
              passphraseFile = passFile;
            };
            s3 = {
              inherit bucket;
              endpoint = "${s3Host}:7070";
              region = "us-east-1";
              path = prefix;
              inherit keyFile secretKeyFile caCertFile;
            };
          };
        };
      };

      networking.nameservers = [ "127.0.0.1" ];

      systemd.services.s3-test-setup = {
        wantedBy = [ "multi-user.target" ];
        before = [
          "versitygw.service"
          "vss-regtest-postgresql.service"
        ];
        requiredBy = [
          "versitygw.service"
          "vss-regtest-postgresql.service"
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          install -d -m 0700 /run/secrets /run/versitygw
          install -d -m 0755 ${gwRoot}/${bucket}
          ${lib.getExe pkgs.openssl} req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -nodes -keyout /run/versitygw/server.key -out /run/versitygw/server.crt \
            -days 1 -subj "/CN=${s3Host}" \
            -addext "subjectAltName=DNS:${s3Host},DNS:${bucket}.${s3Host},IP:127.0.0.1" \
            -addext "basicConstraints=CA:TRUE"
          install -m 0644 /run/versitygw/server.crt ${caCertFile}
          printf '%s\n' '${passSentinel}' > ${passFile}
          printf '%s\n' '${keySentinel}' > ${keyFile}
          printf '%s\n' '${secretSentinel}' > ${secretKeyFile}
          chmod 0600 ${passFile} ${keyFile} ${secretKeyFile}
          printf 'ROOT_ACCESS_KEY_ID=%s\nROOT_SECRET_ACCESS_KEY=%s\n' '${keySentinel}' '${secretSentinel}' > /run/versitygw/env
          chmod 0600 /run/versitygw/env
        '';
      };

      systemd.services.versitygw = {
        description = "Local TLS S3 gateway for pgBackRest test";
        wantedBy = [ "multi-user.target" ];
        after = [ "s3-test-setup.service" ];
        before = [ "vss-regtest-postgresql.service" ];
        serviceConfig = {
          EnvironmentFile = "/run/versitygw/env";
          ExecStart = "${lib.getExe pkgs.versitygw} --port 127.0.0.1:7070 --cert /run/versitygw/server.crt --key /run/versitygw/server.key --region us-east-1 --virtual-domain ${s3Host} posix ${gwRoot}";
          Restart = "on-failure";
        };
      };

      environment.systemPackages = [
        (pkgs.writers.writePython3Bin "vss-call" {
          libraries = [ pkgs.python3Packages.coincurve ];
        } (builtins.readFile ./vss-call.py))
      ]
      ++ config.systemd.services.vss-regtest-postgresql.path
      ++ [
        pkgs.iproute2
        pkgs.strace
      ];
    };

  testScript = ''
    import os
    import re

    psql = "runuser -u vss-regtest-postgresql -- psql --host=/run/vss-regtest-postgresql --dbname=postgres --tuples-only --no-align"
    wrapper = "/run/current-system/sw/bin/pgbackrest-vss-regtest-postgresql"
    sentinels = ["${passSentinel}", "${keySentinel}", "${secretSentinel}"]

    def call(path, body):
        status, _, response = s3.succeed(f"vss-call http://127.0.0.1:18080/vss/{path} ${alice} {body}").strip().partition(" ")
        return int(status), response

    def scan_for_secrets(check_sentinels, expected_markers, extra_files=()):
        units = [
            "vss-regtest-postgresql.service",
            "vss-regtest-postgresql-backup.service",
            "vss-regtest-postgresql-backup-check.service",
        ]
        texts = []
        for u in units:
            texts.append(s3.succeed(f"systemctl cat {u}"))
            texts.append(s3.succeed(f"systemctl show -p ExecStartPre -p ExecStart -p ExecStartPost {u}"))
        texts.append(s3.succeed(f"cat {wrapper}"))
        for extra in extra_files:
            texts.append(s3.succeed(f"cat {extra}"))
        journal = s3.succeed("journalctl -u 'vss-regtest-postgresql*' --no-pager")
        store_paths = set()
        queue = list(re.findall(r"/nix/store/[A-Za-z0-9._+/=-]+", "\n".join(texts)))
        while queue:
            p = queue.pop()
            if p in store_paths or not p.startswith("/nix/store/"):
                continue
            rc, size_out = s3.execute(f"test -f {p} && stat -c %s {p}")
            if rc != 0:
                continue
            size = int(size_out.strip() or "0")
            if size == 0 or size > 262144:
                continue
            rc, content = s3.execute(f"grep -Iq . {p} && cat {p}")
            if rc != 0:
                continue
            store_paths.add(p)
            texts.append(content)
            for child in re.findall(r"/nix/store/[A-Za-z0-9._+/=-]+", content):
                if child not in store_paths:
                    queue.append(child)
        basenames = {os.path.basename(p) for p in store_paths}
        for exp in ["pgbackrest-vss-regtest-postgresql-cmd", "vss-regtest-postgresql-pgbackrest.conf"]:
            assert any(exp in b for b in basenames), f"expected {exp} in {sorted(basenames)}"
        haystack = "\n".join(texts + [journal])
        for expected_marker in expected_markers:
            assert expected_marker in haystack, f"missing marker {expected_marker!r} in scanned files"
        for sec in check_sentinels:
            assert sec not in haystack, "secret leaked in scanned files or journal"

    s3.wait_for_unit("dnsmasq.service")
    s3.wait_for_unit("systemd-resolved.service")
    s3.wait_for_unit("versitygw.service")
    s3.wait_for_open_port(7070)
    s3.wait_for_unit("vss-server-regtest.service")
    s3.wait_for_open_port(18080)

    # S3 endpoint and virtual-host bucket resolve via DNS (systemd-resolved -> dnsmasq), not /etc/hosts.
    hosts = s3.succeed("cat /etc/hosts")
    assert "${s3Host}" not in hosts, hosts
    for fqdn in ["${s3Host}", "${bucket}.${s3Host}"]:
        resolved = s3.succeed(f"resolvectl query {fqdn}")
        assert "127.0.0.1" in resolved, resolved
        ahosts = s3.succeed(f"getent ahostsv4 {fqdn}")
        assert "127.0.0.1" in ahosts, ahosts

    # PostgreSQL keeps listen_addresses empty even when S3 drops PrivateNetwork.
    sockets = s3.succeed("ss -tlnp")
    assert "postgres" not in sockets, sockets

    assert call("putObjects", "${put1}")[0] == 200
    s3.succeed("systemctl start vss-regtest-postgresql-backup-check.service")

    s3.succeed("test -d ${gwRoot}/${bucket}${prefix}/backup/vss-regtest-postgresql")
    s3.succeed("test -d ${gwRoot}/${bucket}${prefix}/archive/vss-regtest-postgresql")

    assert call("putObjects", "${put2}")[0] == 200
    seg = s3.succeed(f"{psql} --command='SELECT pg_walfile_name(pg_current_wal_lsn())'").strip()
    s3.succeed(f"{psql} --command='SELECT pg_switch_wal()'")
    s3.wait_until_succeeds(f"ls ${gwRoot}/${bucket}${prefix}/archive/vss-regtest-postgresql/18-1/{seg[:16]}/{seg}-*", timeout=60)
    s3.succeed("systemctl start vss-regtest-postgresql-backup-check.service")

    markers = ["repo1-type=s3", "repo1-s3-uri-style=host"]
    s3.succeed("printf '%s\\n' 'zz-leak-canary-777' > /tmp/leak-canary")
    caught = False
    try:
        scan_for_secrets(["zz-leak-canary-777"], markers, extra_files=["/tmp/leak-canary"])
    except AssertionError as exc:
        assert "secret leaked" in str(exc), exc
        caught = True
    assert caught, "scan_for_secrets failed to detect planted canary"
    s3.succeed("rm -f /tmp/leak-canary")
    scan_for_secrets(sentinels, markers)

    s3.succeed("systemctl stop vss-server-regtest vss-regtest-postgresql")
    cluster = s3.succeed("ls /var/lib/vss-regtest-postgresql | grep -vx pgbackrest").strip()
    s3.succeed(f"rm -rf /var/lib/vss-regtest-postgresql/{cluster}")

    # Bad S3 credentials log HTTP 403 on backup.info and abort restore with BackupSetInvalidError (75).
    s3.succeed("printf '%s\\n' 'bad-s3-secret' > ${secretKeyFile} && chmod 0600 ${secretKeyFile}")
    rc, bad_err = s3.execute(f"{wrapper} restore 2>&1")
    assert rc == 75 and "HTTP request failed with 403" in bad_err, (rc, bad_err)
    s3.succeed("printf '%s\\n' '${secretSentinel}' > ${secretKeyFile} && chmod 0600 ${secretKeyFile}")

    s3.succeed(f"strace -f -s 4096 -e trace=execve -o /tmp/s3-restore.strace {wrapper} restore")
    trace = s3.succeed("cat /tmp/s3-restore.strace")
    assert "execve(" in trace and "restore:local" in trace
    for sec in sentinels:
        assert sec not in trace, "secret leaked into execve argv"

    # Archive errors during replay must abort recovery with 255 instead of promoting a stale store.
    # Bad credentials trigger HTTP 403 immediately (ProtocolError -> 255 -> FATAL) without waiting on io-timeout retries.
    s3.succeed("printf '%s\\n' 'bad-s3-secret' > ${secretKeyFile} && chmod 0600 ${secretKeyFile}")
    outage_cursor = s3.succeed("journalctl --show-cursor -n 0 | sed -n 's/^-- cursor: //p'").strip()
    rc, _ = s3.execute("systemctl start vss-regtest-postgresql.service")
    s3.succeed("systemctl stop vss-regtest-postgresql.service || true")
    assert rc != 0
    outage_log = s3.succeed(f"journalctl -u vss-regtest-postgresql.service --after-cursor='{outage_cursor}' --no-pager")
    assert "aborting recovery (255)" in outage_log and "FATAL:" in outage_log, outage_log
    s3.succeed(f"test -f /var/lib/vss-regtest-postgresql/{cluster}/recovery.signal")
    s3.succeed("printf '%s\\n' '${secretSentinel}' > ${secretKeyFile} && chmod 0600 ${secretKeyFile}")

    # Verify a stopped S3 endpoint maps RepoInvalidError (103) wrapping HostConnectError to 255 in the shim.
    s3_conf = s3.succeed(f"grep -oE '/nix/store/[^ ]+-vss-regtest-postgresql-pgbackrest\\.conf' {wrapper} | head -1").strip()
    s3_cmd = s3.succeed(f"grep -oE '/nix/store/[^ ]+-pgbackrest-vss-regtest-postgresql-cmd' {s3_conf} | head -1").strip()
    s3.succeed("systemctl stop versitygw.service")
    s3.succeed("install -d -m 0700 /tmp/s3-creds")
    s3.succeed("cp ${passFile} /tmp/s3-creds/pgbackrest-cipher-pass && cp ${keyFile} /tmp/s3-creds/pgbackrest-s3-key && cp ${secretKeyFile} /tmp/s3-creds/pgbackrest-s3-key-secret")
    s3.succeed("chown -R vss-regtest-postgresql:vss-regtest-postgresql /tmp/s3-creds")
    rc, conn_err = s3.execute(
        f"runuser -u vss-regtest-postgresql -- env CREDENTIALS_DIRECTORY=/tmp/s3-creds {s3_cmd} --config={s3_conf} --stanza=vss-regtest-postgresql --io-timeout=1 archive-get 00000002.history /tmp/wal-out 2>&1"
    )
    assert (
        rc == 255
        and "HostConnectError" in conn_err
        and "Connection refused" in conn_err
        and "archive-get failed with exit 103; aborting recovery (255)" in conn_err
    ), (rc, conn_err)
    s3.succeed("rm -rf /tmp/s3-creds")

    s3.succeed("systemctl reset-failed vss-regtest-postgresql.service")
    s3.succeed("systemctl start versitygw.service")
    s3.wait_for_open_port(7070)
    s3.succeed("systemctl start vss-regtest-postgresql vss-server-regtest")
    s3.wait_for_open_port(18080)
    s3.succeed(f"test ! -e /var/lib/vss-regtest-postgresql/{cluster}/recovery.signal")
    assert call("getObject", "${get1}") == (200, "${stored1}"), call("getObject", "${get1}")
    assert call("getObject", "${get2}") == (200, "${stored2}"), call("getObject", "${get2}")

    for unit in [
        "vss-regtest-postgresql.service",
        "vss-regtest-postgresql-backup.service",
        "vss-regtest-postgresql-backup-check.service",
    ]:
        s3.succeed(f"systemd-analyze security --no-pager --threshold=14 {unit}")
  '';
}
