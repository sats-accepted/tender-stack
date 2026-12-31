# Spec: specs/architecture.md: VSS with backups on a second disk: writes before and after the base backup survive the cluster's loss, and VSS outlives the disk.
{ module }:
let
  # Upstream's ping test bodies (.github/workflows/ping-tests.yml:60,64 at 406370659b56), and the same for k2 to k4:
  # put k = "kvv" in store "storeId", unconditionally (version -1), then get k.
  put1 = "0A0773746F726549641A150A026B3110FFFFFFFFFFFFFFFFFF011A046B317631";
  get1 = "0A0773746F7265496412026B31";
  stored1 = "120c0a026b3110011a046b317631";
  put2 = "0A0773746F726549641A150A026B3210FFFFFFFFFFFFFFFFFF011A046B327632";
  get2 = "0A0773746F7265496412026B32";
  stored2 = "120c0a026b3210011a046b327632";
  put3 = "0A0773746F726549641A150A026B3310FFFFFFFFFFFFFFFFFF011A046B337633";
  put4 = "0A0773746F726549641A150A026B3410FFFFFFFFFFFFFFFFFF011A046B347634";
  alice = "0100000000000000000000000000000000000000000000000000000000000000";
  disk = "/mnt/backup";
  repo = "${disk}/vss";
  offsiteCopy = "/var/backups/vss-offsite-copy";
  encRepo = "/var/backups/vss-encrypted";
  passSentinel = "vss-enc-pass-sentinel-9876";
  passFile = "/run/secrets/vss-backup-pass";
in
{
  name = "vss-server-backup";

  nodes = {
    server =
      { config, pkgs, ... }:
      {
        imports = [ module ];
        services.tender-stack.vss-server.regtest = {
          enable = true;
          backup = {
            enable = true;
            directory = repo;
            archiveTimeout = 10;
          };
        };
        virtualisation = {
          emptyDiskImages = [ 512 ];
          fileSystems.${disk} = {
            device = "/dev/vdb";
            fsType = "ext4";
            autoFormat = true;
            # As a host must, or a missing disk stops the boot at local-fs.target.
            options = [ "nofail" ];
          };
        };
        environment.systemPackages = [
          (pkgs.writers.writePython3Bin "vss-call" {
            libraries = [ pkgs.python3Packages.coincurve ];
          } (builtins.readFile ./vss-call.py))
        ]
        ++ config.systemd.services.vss-regtest-postgresql.path
        ++ [ pkgs.zstd ];
      };

    encrypted =
      { config, pkgs, ... }:
      {
        imports = [ module ];
        services.tender-stack.vss-server.regtest = {
          enable = true;
          backup = {
            enable = true;
            directory = encRepo;
            archiveTimeout = 10;
            encryption = {
              enable = true;
              passphraseFile = passFile;
            };
          };
        };
        systemd.services.seed-backup-secret = {
          wantedBy = [ "multi-user.target" ];
          before = [ "vss-regtest-postgresql.service" ];
          requiredBy = [ "vss-regtest-postgresql.service" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            install -d -m 0700 /run/secrets
            printf '%s\n' '${passSentinel}' > ${passFile}
            chmod 0600 ${passFile}
          '';
        };
        environment.systemPackages = [
          (pkgs.writers.writePython3Bin "vss-call" {
            libraries = [ pkgs.python3Packages.coincurve ];
          } (builtins.readFile ./vss-call.py))
        ]
        ++ config.systemd.services.vss-regtest-postgresql.path
        ++ [ pkgs.strace ];
      };

    missingDisk =
      { pkgs, ... }:
      {
        imports = [ module ];
        services.tender-stack.vss-server.regtest = {
          enable = true;
          backup = {
            enable = true;
            directory = repo;
            archiveTimeout = 10;
          };
        };
        virtualisation.fileSystems.${disk} = {
          device = "/dev/disk/by-label/missing-backup-disk";
          fsType = "ext4";
          options = [
            "nofail"
            "x-systemd.device-timeout=2s"
          ];
        };
        environment.systemPackages = [
          (pkgs.writers.writePython3Bin "vss-call" {
            libraries = [ pkgs.python3Packages.coincurve ];
          } (builtins.readFile ./vss-call.py))
        ];
      };
  };

  testScript = ''
    import os
    import re
    import time

    pgbackrest = "runuser -u vss-regtest-postgresql -- /run/current-system/sw/bin/pgbackrest-vss-regtest-postgresql"
    psql = "runuser -u vss-regtest-postgresql -- psql --host=/run/vss-regtest-postgresql --dbname=postgres --tuples-only --no-align"

    def call(path, body):
        status, _, response = server.succeed(f"vss-call http://127.0.0.1:18080/vss/{path} ${alice} {body}").strip().partition(" ")
        return int(status), response

    def after(cursor, unit, text):
        server.succeed(f"journalctl -u {unit} --after-cursor='{cursor}' | grep -q '{text}'")

    def cursor():
        return server.succeed("journalctl --show-cursor -n 0 | sed -n 's/^-- cursor: //p'").strip()

    def info():
        import json
        return json.loads(server.succeed(f"{pgbackrest} info --output=json"))[0]

    def walfile():
        return server.succeed(f"{psql} --command='SELECT pg_walfile_name(pg_current_wal_lsn())'").strip()

    def archived(segment):
        return f"ls ${repo}/archive/vss-regtest-postgresql/18-1/{segment[:16]}/{segment}-*.zst"

    server.wait_for_unit("vss-server-regtest.service")
    server.wait_for_open_port(18080)
    assert server.succeed("findmnt -n -o SOURCE --target ${repo}").strip() == "/dev/vdb"

    wants_mounts = server.succeed("systemctl show -P WantsMountsFor vss-regtest-postgresql.service").strip().split()
    assert "${repo}" in wants_mounts, wants_mounts
    after_units = server.succeed("systemctl show -P After vss-regtest-postgresql.service").strip().split()
    assert "mnt-backup.mount" in after_units, after_units
    mnt_active = int(server.succeed("systemctl show -P ActiveEnterTimestampMonotonic mnt-backup.mount").strip())
    pg_inactive_exit = int(server.succeed("systemctl show -P InactiveExitTimestampMonotonic vss-regtest-postgresql.service").strip())
    pg_main_start = int(server.succeed("systemctl show -P ExecMainStartTimestampMonotonic vss-regtest-postgresql.service").strip())
    assert 0 < mnt_active <= pg_inactive_exit <= pg_main_start, (mnt_active, pg_inactive_exit, pg_main_start)

    assert call("putObjects", "${put1}")[0] == 200

    # The check timer's first run, a minute after boot, takes the first backup itself.
    server.wait_until_succeeds("journalctl -u vss-regtest-postgresql-backup-check | grep -q 'backup command end: completed successfully'", timeout=180)
    server.wait_until_succeeds("systemctl show -P Result vss-regtest-postgresql-backup-check | grep -qx success")
    status = info()
    assert status["status"]["code"] == 0 and [b["type"] for b in status["backup"]] == ["full"], status

    # k2 lands after the base backup; archive_timeout alone carries its segment to the repository.
    assert call("putObjects", "${put2}")[0] == 200
    segment = walfile()
    start = time.monotonic()
    server.wait_until_succeeds(archived(segment), timeout=60)
    print(f"{segment} archived after {time.monotonic() - start:.0f} s")
    assert server.succeed(f"zstd -q -d -c $({archived(segment)}) | wc -c").strip() == "1048576"

    # The module's directory is owner-only; pgBackRest's neutral umask makes its files 0640 inside it.
    label = status["backup"][0]["label"]
    modes = server.succeed(
        f"stat -c '%a %U' ${repo} ${repo}/archive/vss-regtest-postgresql ${repo}/archive/vss-regtest-postgresql/18-1/{segment[:16]}/{segment}-*.zst ${repo}/backup/vss-regtest-postgresql/{label}/backup.manifest"
    ).split("\n")
    assert modes[:4] == ["700 vss-regtest-postgresql", "750 vss-regtest-postgresql", "640 vss-regtest-postgresql", "640 vss-regtest-postgresql"], modes

    assert server.succeed("systemctl is-active vss-regtest-postgresql.service").strip() == "active"
    assert server.succeed("systemctl is-active vss-server-regtest.service").strip() == "active"
    server.succeed("runuser -u vss-regtest-postgresql -- touch ${repo}/backup/vss-regtest-postgresql/stray.pgbackrest.tmp")
    server.succeed("install -d -m 0700 -o vss-regtest-postgresql -g vss-regtest-postgresql ${offsiteCopy}")
    server.succeed("tar --exclude='*.pgbackrest.tmp' -cpf - -C ${repo} . | tar -xpf - -C ${offsiteCopy}")
    server.succeed("rm -f ${repo}/backup/vss-regtest-postgresql/stray.pgbackrest.tmp")
    server.fail("test -e ${offsiteCopy}/backup/vss-regtest-postgresql/stray.pgbackrest.tmp")

    # The jobs never start the cluster: a timer firing mid-restore must not.
    server.succeed("systemctl stop vss-server-regtest vss-regtest-postgresql")
    c = cursor()
    server.fail("systemctl start vss-regtest-postgresql-backup")
    after(c, "vss-regtest-postgresql-backup", "Dependency failed for Full pgBackRest backup")
    assert server.succeed("systemctl is-active vss-regtest-postgresql || true").strip() == "inactive"

    # Lose the cluster, restore it, and read both writes back through vss-server-regtest.
    cluster = server.succeed("ls /var/lib/vss-regtest-postgresql | grep -vx pgbackrest").strip()
    server.succeed(f"rm -rf /var/lib/vss-regtest-postgresql/{cluster}")
    server.succeed(f"{pgbackrest} restore")
    server.succeed("systemctl start vss-regtest-postgresql vss-server-regtest")
    server.wait_for_open_port(18080)
    assert call("getObject", "${get1}") == (200, "${stored1}"), call("getObject", "${get1}")
    assert call("getObject", "${get2}") == (200, "${stored2}"), call("getObject", "${get2}")

    # Archiving resumes on the restored cluster's new timeline. Started together, as the timers can at midnight,
    # the backup and the check queue on one lock rather than fail on pgBackRest's.
    c = cursor()
    server.succeed("systemctl start --no-block vss-regtest-postgresql-backup vss-regtest-postgresql-backup-check")
    for unit in ["vss-regtest-postgresql-backup", "vss-regtest-postgresql-backup-check"]:
        server.wait_until_succeeds(f"journalctl -u {unit} --after-cursor='{c}' | grep -q -e 'Finished' -e 'Failed'", timeout=120)
        after(c, unit, "Finished")
    assert len(info()["backup"]) == 2

    # A backup file whose content no longer matches its checksum: verify counts it, prints the report and exits 0.
    c = cursor()
    server.succeed(f"echo 17 | zstd -q -c > ${repo}/backup/vss-regtest-postgresql/{label}/pg_data/PG_VERSION.zst")
    server.fail("systemctl start vss-regtest-postgresql-backup")
    after(c, "vss-regtest-postgresql-backup", "status: error")

    # A WAL segment it cannot parse: verify exits with an error instead.
    first = server.succeed("ls ${repo}/archive/vss-regtest-postgresql/18-1/0000000100000000/*.zst | head -1").strip()
    c = cursor()
    server.succeed(f"head -c 1048576 /dev/zero | zstd -q -c > {first}")
    server.fail("systemctl start vss-regtest-postgresql-backup")
    after(c, "vss-regtest-postgresql-backup", "ERROR: \\[029\\]: first page header in WAL file is expected to be in long format")

    # Right after a start, only archive_timeout can switch the segment k3 lands in.
    server.succeed("systemctl restart vss-regtest-postgresql vss-server-regtest")
    server.wait_for_open_port(18080)
    segment = walfile()
    assert call("putObjects", "${put3}")[0] == 200
    server.wait_until_succeeds(archived(segment), timeout=60)

    # The repository's disk fails to mount: PostgreSQL starts and VSS serves, archiving fails without writing a file to
    # the root disk, and the jobs fail on the mount.
    mount = server.succeed("systemd-escape -p --suffix=mount ${disk}").strip()
    server.succeed(f"systemctl stop vss-server-regtest vss-regtest-postgresql {mount}")
    server.succeed(f"mkdir -p /run/systemd/system/{mount}.d && printf '[Mount]\\nType=xfs\\n' > /run/systemd/system/{mount}.d/broken.conf && systemctl daemon-reload")
    c = cursor()
    server.succeed("systemctl start vss-regtest-postgresql vss-server-regtest")
    server.wait_for_open_port(18080)
    server.fail("findmnt ${disk}")
    segment = walfile()
    assert call("putObjects", "${put4}")[0] == 200
    server.wait_until_succeeds(f"journalctl -u vss-regtest-postgresql --after-cursor='{c}' | grep -q 'archive command failed with exit code'", timeout=60)
    assert server.succeed("find ${disk} -type f").strip() == ""
    server.fail("systemctl start vss-regtest-postgresql-backup-check")
    after(c, "vss-regtest-postgresql-backup-check", "Dependency failed for Check")

    # The disk returns: k4's segment reaches it with no restart of PostgreSQL.
    pid = server.succeed("systemctl show -P MainPID vss-regtest-postgresql").strip()
    server.succeed(f"rm -r /run/systemd/system/{mount}.d && systemctl daemon-reload && systemctl start {mount}")
    server.wait_until_succeeds(archived(segment), timeout=120)
    assert server.succeed("systemctl show -P MainPID vss-regtest-postgresql").strip() == pid
    server.succeed("systemctl start vss-regtest-postgresql-backup-check")

    # Enabling encryption on an existing plaintext repository fails loudly.
    plain_conf = server.succeed("grep -oE '/nix/store/[^ ]+-vss-regtest-postgresql-pgbackrest\\.conf' /run/current-system/sw/bin/pgbackrest-vss-regtest-postgresql | head -1").strip()
    plain_cmd = server.succeed("grep -oE '/nix/store/[^ ]+-pgbackrest-vss-regtest-postgresql-cmd' " + plain_conf + " | head -1").strip()
    plain_bin = server.succeed("grep -oE '/nix/store/[^ ]+-pgbackrest-[^/ ]+/bin/pgbackrest' " + plain_cmd + " | head -1").strip()
    rc, enc_err = server.execute(
        f"runuser -u vss-regtest-postgresql -- env PGBACKREST_REPO1_CIPHER_PASS=testpass {plain_bin} --config={plain_conf} --stanza=vss-regtest-postgresql --repo1-cipher-type=aes-256-cbc check 2>&1"
    )
    assert rc == 95 and "is or was the repo encrypted" in enc_err, (rc, enc_err)

    # systemd-analyze scores exposure in tenths: fail on any regression.
    server.succeed("systemd-analyze security --no-pager --threshold=5 vss-regtest-postgresql.service")
    server.succeed("systemd-analyze security --no-pager --threshold=5 vss-regtest-postgresql-backup.service")
    server.succeed("systemd-analyze security --no-pager --threshold=5 vss-regtest-postgresql-backup-check.service")

    server.succeed("systemctl stop vss-server-regtest vss-regtest-postgresql")
    server.succeed(f"rm -rf /var/lib/vss-regtest-postgresql/{cluster}")
    server.succeed("rm -rf ${repo} && install -d -m 0700 -o vss-regtest-postgresql -g vss-regtest-postgresql ${repo}")
    server.succeed("tar -cpf - -C ${offsiteCopy} . | tar -xpf - -C ${repo}")
    server.fail("test -e ${repo}/backup/vss-regtest-postgresql/stray.pgbackrest.tmp")
    server.succeed(f"{pgbackrest} restore")
    server.succeed("systemctl start vss-regtest-postgresql vss-server-regtest")
    server.wait_for_open_port(18080)
    assert call("getObject", "${get1}") == (200, "${stored1}"), call("getObject", "${get1}")
    assert call("getObject", "${get2}") == (200, "${stored2}"), call("getObject", "${get2}")

    # pg_ctl -w treats PM_STATUS_STANDBY as ready before WAL replay ends (specs/upstream-evidence.md).
    for _ in range(3):
        server.succeed(f"{psql} --command='SELECT pg_log_standby_snapshot()'")
        last_seg = walfile()
        server.succeed(f"{psql} --command='SELECT pg_switch_wal()'")
        server.wait_until_succeeds(
            f"ls ${repo}/archive/vss-regtest-postgresql/18-1/{last_seg[:16]}/{last_seg}-*.zst",
            timeout=60,
        )

    slow_dir = "/var/lib/vss-regtest-postgresql/pgbackrest"
    slow_wrapper = f"{slow_dir}/slow-restore.sh"
    pg_bin = server.succeed("dirname \"$(readlink -f /run/current-system/sw/bin/pg_ctl)\"").strip()

    server.succeed("systemctl stop vss-server-regtest vss-regtest-postgresql")
    server.succeed(f"rm -rf /var/lib/vss-regtest-postgresql/{cluster} {slow_dir}/wal-count {slow_dir}/sleep-done")
    server.succeed(f"{pgbackrest} restore")
    auto_conf = f"/var/lib/vss-regtest-postgresql/{cluster}/postgresql.auto.conf"
    orig_cmd = server.succeed(
        f"sed -n \"s/^restore_command = '\\(.*\\)'$/\\1/p\" {auto_conf}"
    ).strip()
    assert "archive-get" in orig_cmd, orig_cmd
    orig_prefix = orig_cmd.rsplit(" %f", 1)[0]
    script = (
        "#!/bin/sh\n"
        "export PATH=/run/current-system/sw/bin\n"
        "f=\"$1\"\n"
        "p=\"$2\"\n"
        "if [ \"''${#f}\" -eq 24 ]; then\n"
        f"  n=$(cat {slow_dir}/wal-count 2>/dev/null || echo 0)\n"
        "  n=$((n + 1))\n"
        f"  echo \"$n\" > {slow_dir}/wal-count\n"
        "  if [ \"$n\" -eq 4 ]; then\n"
        "    sleep 4\n"
        f"    touch {slow_dir}/sleep-done\n"
        "  fi\n"
        "fi\n"
        f"exec {orig_prefix} \"$f\" \"$p\"\n"
    )
    server.succeed(f"cat > {slow_wrapper} <<'EOF'\n{script}EOF\nchown vss-regtest-postgresql:vss-regtest-postgresql {slow_wrapper} && chmod 0755 {slow_wrapper}")
    server.succeed(
        f"sed -i \"/^restore_command =/d\" {auto_conf} && "
        f"printf \"restore_command = '{slow_wrapper} %%f %%p'\\nhot_standby = off\\n\" >> {auto_conf} && "
        f"chown vss-regtest-postgresql:vss-regtest-postgresql {auto_conf}"
    )

    server.succeed("install -d -m 0755 -o vss-regtest-postgresql -g vss-regtest-postgresql /run/vss-regtest-postgresql")
    t0 = time.monotonic()
    rc, pg_ctl_out = server.execute(
        f"runuser -u vss-regtest-postgresql -- {pg_bin}/pg_ctl -D /var/lib/vss-regtest-postgresql/{cluster} "
        f"-l /tmp/pg-ctl-recovery.log -w -t 30 "
        f"-o '-c listen_addresses= -c unix_socket_directories=/run/vss-regtest-postgresql -c dynamic_shared_memory_type=sysv' start 2>&1"
    )
    if rc != 0:
        log_txt = server.succeed("cat /tmp/pg-ctl-recovery.log || true")
        raise AssertionError(f"pg_ctl start failed (rc={rc}): {pg_ctl_out}\n--- log ---\n{log_txt}")
    pg_ctl_elapsed = time.monotonic() - t0
    server.succeed(f"test -e /var/lib/vss-regtest-postgresql/{cluster}/recovery.signal")
    server.fail(f"test -e {slow_dir}/sleep-done")
    pid_status = server.succeed(f"sed -n 8p /var/lib/vss-regtest-postgresql/{cluster}/postmaster.pid").strip()
    assert pid_status == "standby", pid_status
    rc, early_psql_err = server.execute(f"{psql} --command='SELECT 1' 2>&1")
    assert rc == 2 and "the database system is not accepting connections" in early_psql_err and "Hot standby mode is disabled." in early_psql_err, (rc, early_psql_err)
    print(f"pg_ctl -w (hot_standby=off) returned in {pg_ctl_elapsed:.2f}s while recovery was still running (pid_status={pid_status})")

    server.wait_until_succeeds(
        f"{psql} --command='SELECT pg_is_in_recovery()' | grep -qx f",
        timeout=30,
    )
    server.succeed(f"test -e {slow_dir}/sleep-done")
    server.fail(f"test -e /var/lib/vss-regtest-postgresql/{cluster}/recovery.signal")
    rows = server.succeed(
        "runuser -u vss-regtest-postgresql -- psql --host=/run/vss-regtest-postgresql --dbname=vss_regtest --tuples-only --no-align "
        "--command='SELECT count(*) FROM vss_db'"
    ).strip()
    assert int(rows) >= 2, rows
    server.succeed(f"runuser -u vss-regtest-postgresql -- {pg_bin}/pg_ctl -D /var/lib/vss-regtest-postgresql/{cluster} -m fast stop")

    server.succeed(
        f"sed -i '/^restore_command =/d;/^hot_standby =/d' {auto_conf} && "
        f"chown vss-regtest-postgresql:vss-regtest-postgresql {auto_conf} && "
        f"rm -f {slow_wrapper} {slow_dir}/wal-count {slow_dir}/sleep-done /tmp/pg-ctl-recovery.log && "
        f"systemctl reset-failed vss-regtest-postgresql.service"
    )

    # Trigger once hot standby is active (pg_is_in_recovery() = t), i.e. after postmaster has sent sd_notify READY=1.
    slow_post_script = (
        "#!/bin/sh\n"
        "export PATH=/run/current-system/sw/bin\n"
        "f=\"$1\"\n"
        "p=\"$2\"\n"
        f"if [ \"''${{#f}}\" -eq 24 ] && [ ! -e {slow_dir}/triggered ] && "
        "psql --host=/run/vss-regtest-postgresql --dbname=postgres --no-psqlrc --tuples-only --no-align "
        "--command='SELECT pg_is_in_recovery()' 2>/dev/null | grep -qx t; then\n"
        f"  touch {slow_dir}/triggered\n"
        "  sleep 4\n"
        f"  touch {slow_dir}/sleep-done\n"
        "fi\n"
        f"exec {orig_prefix} \"$f\" \"$p\"\n"
    )
    server.succeed(f"rm -rf /var/lib/vss-regtest-postgresql/{cluster} {slow_dir}/wal-count {slow_dir}/triggered {slow_dir}/sleep-done")
    server.succeed(f"{pgbackrest} restore")
    server.succeed(f"cat > {slow_wrapper} <<'EOF'\n{slow_post_script}EOF\nchown vss-regtest-postgresql:vss-regtest-postgresql {slow_wrapper} && chmod 0755 {slow_wrapper}")
    server.succeed(
        f"sed -i \"/^restore_command =/d\" {auto_conf} && "
        f"printf \"restore_command = '{slow_wrapper} %%f %%p'\\n\" >> {auto_conf} && "
        f"chown vss-regtest-postgresql:vss-regtest-postgresql {auto_conf}"
    )

    c = cursor()
    t0 = time.monotonic()
    server.succeed("systemctl start vss-regtest-postgresql.service")
    svc_elapsed = time.monotonic() - t0
    assert svc_elapsed >= 4.0, svc_elapsed
    server.succeed(f"test -e {slow_dir}/sleep-done")
    server.fail(f"test -e /var/lib/vss-regtest-postgresql/{cluster}/recovery.signal")
    assert server.succeed(f"{psql} --command='SELECT pg_is_in_recovery()'").strip() == "f"
    recovery_journal = server.succeed(f"journalctl -u vss-regtest-postgresql.service --after-cursor='{c}' --no-pager")
    assert "database system is ready to accept read-only connections" in recovery_journal, recovery_journal
    assert "archive recovery complete" in recovery_journal, recovery_journal
    assert "checkpoint starting: immediate force wait" in recovery_journal, recovery_journal
    assert recovery_journal.index("archive recovery complete") < recovery_journal.index("checkpoint starting: immediate force wait"), recovery_journal
    assert "restartpoint starting: immediate wait" not in recovery_journal, recovery_journal
    print(f"systemctl start waited {svc_elapsed:.2f}s until WAL recovery completed")

    server.succeed("systemctl start vss-regtest-postgresql-backup-check.service")
    server.succeed("systemctl start vss-server-regtest.service")
    server.wait_for_open_port(18080)
    assert call("getObject", "${get1}") == (200, "${stored1}"), call("getObject", "${get1}")
    assert call("getObject", "${get2}") == (200, "${stored2}"), call("getObject", "${get2}")
    assert call("putObjects", "${put3}")[0] == 200

    abort_wrapper = f"{slow_dir}/abort-restore.sh"
    abort_script = (
        "#!/bin/sh\n"
        "export PATH=/run/current-system/sw/bin\n"
        "f=\"$1\"\n"
        "p=\"$2\"\n"
        f"if [ \"''${{#f}}\" -eq 24 ] && [ ! -e {slow_dir}/triggered ] && "
        "psql --host=/run/vss-regtest-postgresql --dbname=postgres --no-psqlrc --tuples-only --no-align "
        "--command='SELECT pg_is_in_recovery()' 2>/dev/null | grep -qx t; then\n"
        f"  touch {slow_dir}/triggered\n"
        "  sleep 1\n"
        "  exit 255\n"
        "fi\n"
        f"exec {orig_prefix} \"$f\" \"$p\"\n"
    )
    server.succeed("systemctl stop vss-server-regtest vss-regtest-postgresql")
    server.succeed(f"rm -rf /var/lib/vss-regtest-postgresql/{cluster} {slow_dir}/wal-count {slow_dir}/triggered {slow_dir}/sleep-done")
    server.succeed(f"{pgbackrest} restore")
    server.succeed(f"cat > {abort_wrapper} <<'EOF'\n{abort_script}EOF\nchown vss-regtest-postgresql:vss-regtest-postgresql {abort_wrapper} && chmod 0755 {abort_wrapper}")
    server.succeed(
        f"sed -i \"/^restore_command =/d\" {auto_conf} && "
        f"printf \"restore_command = '{abort_wrapper} %%f %%p'\\n\" >> {auto_conf} && "
        f"chown vss-regtest-postgresql:vss-regtest-postgresql {auto_conf}"
    )

    c = cursor()
    t0 = time.monotonic()
    rc, _ = server.execute("systemctl start vss-regtest-postgresql.service")
    fail_elapsed = time.monotonic() - t0
    assert rc != 0, "systemctl start succeeded despite aborted recovery"
    assert fail_elapsed < 15.0, f"aborted recovery took {fail_elapsed:.2f}s (expected fast-fail < 15s)"
    print(f"aborted WAL recovery failed fast in {fail_elapsed:.2f}s")
    server.succeed("systemctl stop vss-regtest-postgresql.service")
    abort_journal = server.succeed(f"journalctl -u vss-regtest-postgresql.service --after-cursor='{c}' --no-pager")
    assert "database system is ready to accept read-only connections" in abort_journal, abort_journal
    assert "child process exited with exit code 255" in abort_journal, abort_journal
    assert "postmaster exited before recovery completed" in abort_journal, abort_journal

    server.succeed(f"rm -rf /var/lib/vss-regtest-postgresql/{cluster} {slow_wrapper} {abort_wrapper} {slow_dir}/wal-count {slow_dir}/triggered {slow_dir}/sleep-done")
    server.succeed(f"{pgbackrest} restore")
    server.succeed("systemctl reset-failed vss-regtest-postgresql.service")
    server.succeed("systemctl start vss-regtest-postgresql vss-server-regtest")
    server.wait_for_open_port(18080)
    assert call("getObject", "${get1}") == (200, "${stored1}"), call("getObject", "${get1}")
    assert call("getObject", "${get2}") == (200, "${stored2}"), call("getObject", "${get2}")

    def scan_for_secrets(machine, secrets, expected_basenames, expected_marker, extra_files=()):
        units = [
            "vss-regtest-postgresql.service",
            "vss-regtest-postgresql-backup.service",
            "vss-regtest-postgresql-backup-check.service",
        ]
        texts = []
        for u in units:
            texts.append(machine.succeed(f"systemctl cat {u}"))
            texts.append(machine.succeed(f"systemctl show -p ExecStartPre -p ExecStart -p ExecStartPost {u}"))
        texts.append(machine.succeed("cat /run/current-system/sw/bin/pgbackrest-vss-regtest-postgresql"))
        for extra in extra_files:
            texts.append(machine.succeed(f"cat {extra}"))
        journal = machine.succeed("journalctl -u 'vss-regtest-postgresql*' --no-pager")
        store_paths = set()
        queue = list(re.findall(r"/nix/store/[A-Za-z0-9._+/=-]+", "\n".join(texts)))
        while queue:
            p = queue.pop()
            if p in store_paths or not p.startswith("/nix/store/"):
                continue
            rc, size_out = machine.execute(f"test -f {p} && stat -c %s {p}")
            if rc != 0:
                continue
            size = int(size_out.strip() or "0")
            if size == 0 or size > 262144:
                continue
            rc, content = machine.execute(f"grep -Iq . {p} && cat {p}")
            if rc != 0:
                continue
            store_paths.add(p)
            texts.append(content)
            for child in re.findall(r"/nix/store/[A-Za-z0-9._+/=-]+", content):
                if child not in store_paths:
                    queue.append(child)
        basenames = {os.path.basename(p) for p in store_paths}
        for exp in expected_basenames:
            assert any(exp in b for b in basenames), f"expected {exp} in {sorted(basenames)}"
        haystack = "\n".join(texts + [journal])
        assert expected_marker in haystack, f"missing marker {expected_marker!r} in scanned files"
        for s in secrets:
            assert s not in haystack, "secret leaked in scanned files or journal"

    def enc_call(path, body):
        status, _, response = encrypted.succeed(f"vss-call http://127.0.0.1:18080/vss/{path} ${alice} {body}").strip().partition(" ")
        return int(status), response

    enc_psql = "runuser -u vss-regtest-postgresql -- psql --host=/run/vss-regtest-postgresql --dbname=postgres --tuples-only --no-align"
    enc_wrapper = "/run/current-system/sw/bin/pgbackrest-vss-regtest-postgresql"

    encrypted.wait_for_unit("vss-server-regtest.service")
    encrypted.wait_for_open_port(18080)
    assert enc_call("putObjects", "${put1}")[0] == 200
    encrypted.succeed("systemctl start vss-regtest-postgresql-backup-check.service")
    assert enc_call("putObjects", "${put2}")[0] == 200
    enc_seg = encrypted.succeed(f"{enc_psql} --command='SELECT pg_walfile_name(pg_current_wal_lsn())'").strip()
    encrypted.succeed(f"{enc_psql} --command='SELECT pg_switch_wal()'")
    encrypted.wait_until_succeeds(f"ls ${encRepo}/archive/vss-regtest-postgresql/18-1/{enc_seg[:16]}/{enc_seg}-*.zst", timeout=60)
    encrypted.succeed("systemctl start vss-regtest-postgresql-backup-check.service")

    rc, nonroot_err = encrypted.execute(f"runuser -u vss-regtest-postgresql -- {enc_wrapper} info 2>&1")
    assert rc == 1 and "run as root" in nonroot_err, (rc, nonroot_err)

    encrypted.succeed("printf '%s\\n' 'zz-leak-canary-777' > /tmp/leak-canary")
    caught = False
    try:
        scan_for_secrets(
            encrypted,
            ["zz-leak-canary-777"],
            ["pgbackrest-vss-regtest-postgresql-cmd", "vss-regtest-postgresql-pgbackrest.conf"],
            "repo1-cipher-type=aes-256-cbc",
            extra_files=["/tmp/leak-canary"],
        )
    except AssertionError:
        caught = True
    assert caught, "scan_for_secrets failed to detect planted canary"
    encrypted.succeed("rm -f /tmp/leak-canary")

    scan_for_secrets(
        encrypted,
        ["${passSentinel}"],
        ["pgbackrest-vss-regtest-postgresql-cmd", "vss-regtest-postgresql-pgbackrest.conf"],
        "repo1-cipher-type=aes-256-cbc",
    )

    encrypted.succeed("systemctl stop vss-server-regtest vss-regtest-postgresql")
    enc_cluster = encrypted.succeed("ls /var/lib/vss-regtest-postgresql | grep -vx pgbackrest").strip()
    encrypted.succeed(f"rm -rf /var/lib/vss-regtest-postgresql/{enc_cluster}")

    encrypted.succeed("printf '%s\\n' 'wrong-passphrase-1234' > ${passFile} && chmod 0600 ${passFile}")
    rc, wrong_err = encrypted.execute(f"{enc_wrapper} restore 2>&1")
    assert rc == 75 and "FormatError" in wrong_err and "no backup set found to restore" in wrong_err, (rc, wrong_err)
    encrypted.succeed("printf '%s\\n' '${passSentinel}' > ${passFile} && chmod 0600 ${passFile}")

    encrypted.succeed(f"strace -f -s 4096 -e trace=execve -o /tmp/restore.strace {enc_wrapper} restore")
    trace = encrypted.succeed("cat /tmp/restore.strace")
    assert "execve(" in trace and "restore:local" in trace
    assert "${passSentinel}" not in trace, "passphrase leaked into execve argv"

    encrypted.succeed("systemctl start vss-regtest-postgresql vss-server-regtest")
    encrypted.wait_for_open_port(18080)
    assert enc_call("getObject", "${get1}") == (200, "${stored1}"), enc_call("getObject", "${get1}")
    assert enc_call("getObject", "${get2}") == (200, "${stored2}"), enc_call("getObject", "${get2}")

    # Root ignores inherited CREDENTIALS_DIRECTORY and PGBACKREST_* variables and drops privileges via runuser.
    encrypted.succeed(f"CREDENTIALS_DIRECTORY=/tmp/nonexistent PGBACKREST_REPO1_PATH=/nonexistent {enc_wrapper} info")

    # Missing or empty credentials fail archive-get with 255 in pgbackrest-*-cmd, and empty fails with 1 in the wrapper.
    enc_conf = encrypted.succeed(f"grep -oE '/nix/store/[^ ]+-vss-regtest-postgresql-pgbackrest\\.conf' {enc_wrapper} | head -1").strip()
    enc_cmd = encrypted.succeed(f"grep -oE '/nix/store/[^ ]+-pgbackrest-vss-regtest-postgresql-cmd' {enc_conf} | head -1").strip()
    encrypted.succeed("install -d -m 0700 /tmp/missing-creds /tmp/empty-creds && : > /tmp/empty-creds/pgbackrest-cipher-pass")
    rc, cmd_missing_err = encrypted.execute(
        f"CREDENTIALS_DIRECTORY=/tmp/missing-creds {enc_cmd} archive-get 000000010000000000000001 /tmp/unused 2>&1"
    )
    assert rc == 255 and "credential pgbackrest-cipher-pass is missing or unreadable" in cmd_missing_err, (rc, cmd_missing_err)
    rc, cmd_empty_err = encrypted.execute(
        f"CREDENTIALS_DIRECTORY=/tmp/empty-creds {enc_cmd} archive-get 000000010000000000000001 /tmp/unused 2>&1"
    )
    assert rc == 255 and "credential pgbackrest-cipher-pass is empty" in cmd_empty_err, (rc, cmd_empty_err)
    encrypted.succeed("rm -rf /tmp/missing-creds /tmp/empty-creds")

    encrypted.succeed(": > ${passFile} && chmod 0600 ${passFile}")
    rc, wrap_empty_err = encrypted.execute(f"{enc_wrapper} info 2>&1")
    assert rc == 1 and "is empty" in wrap_empty_err, (rc, wrap_empty_err)

    # Missing secret fails all three units with status=243/CREDENTIALS on ExecStartPre.
    encrypted.succeed("rm -f ${passFile}")
    for job in ["vss-regtest-postgresql-backup.service", "vss-regtest-postgresql-backup-check.service"]:
        jc = encrypted.succeed("journalctl --show-cursor -n 0 | sed -n 's/^-- cursor: //p'").strip()
        rc, _ = encrypted.execute(f"systemctl start {job}")
        assert rc != 0, job
        encrypted.succeed(
            f"journalctl -u {job} --after-cursor='{jc}' | grep -q 'status=243/CREDENTIALS'"
        )

    encrypted.succeed("systemctl stop vss-server-regtest vss-regtest-postgresql")
    miss_cursor = encrypted.succeed("journalctl --show-cursor -n 0 | sed -n 's/^-- cursor: //p'").strip()
    rc, _ = encrypted.execute("systemctl start vss-regtest-postgresql.service")
    assert rc != 0
    encrypted.succeed(
        f"journalctl -u vss-regtest-postgresql.service --after-cursor='{miss_cursor}' | grep -q 'status=243/CREDENTIALS'"
    )

    encrypted.succeed("systemd-analyze security --no-pager --threshold=5 vss-regtest-postgresql.service")
    encrypted.succeed("systemd-analyze security --no-pager --threshold=5 vss-regtest-postgresql-backup.service")
    encrypted.succeed("systemd-analyze security --no-pager --threshold=5 vss-regtest-postgresql-backup-check.service")

    def missing_call(path, body):
        status, _, response = missingDisk.succeed(f"vss-call http://127.0.0.1:18080/vss/{path} ${alice} {body}").strip().partition(" ")
        return int(status), response

    missingDisk.wait_for_unit("multi-user.target")
    missingDisk.wait_for_unit("vss-server-regtest.service")
    missingDisk.wait_for_open_port(18080)
    missingDisk.fail("findmnt ${disk}")

    missing_wants = missingDisk.succeed("systemctl show -P WantsMountsFor vss-regtest-postgresql.service").strip().split()
    assert "${repo}" in missing_wants, missing_wants
    missing_after = missingDisk.succeed("systemctl show -P After vss-regtest-postgresql.service").strip().split()
    assert "mnt-backup.mount" in missing_after, missing_after
    assert missingDisk.succeed("systemctl is-active vss-regtest-postgresql.service").strip() == "active"

    assert missing_call("putObjects", "${put1}")[0] == 200
    assert missing_call("getObject", "${get1}") == (200, "${stored1}"), missing_call("getObject", "${get1}")
    assert missingDisk.succeed("find ${disk} -type f").strip() == ""

    for job, expected_msg in [
        ("vss-regtest-postgresql-backup.service", "Dependency failed for Full pgBackRest backup"),
        ("vss-regtest-postgresql-backup-check.service", "Dependency failed for Check"),
    ]:
        req_mounts = missingDisk.succeed(f"systemctl show -P RequiresMountsFor {job}").strip().split()
        assert "${repo}" in req_mounts, (job, req_mounts)
        mc = missingDisk.succeed("journalctl --show-cursor -n 0 | sed -n 's/^-- cursor: //p'").strip()
        missingDisk.fail(f"systemctl start {job}")
        journal_out = missingDisk.succeed(f"journalctl -u {job} --after-cursor='{mc}' --no-pager")
        assert expected_msg in journal_out, (job, journal_out)
  '';
}
