# Spec 01: VSS with backups on a second disk: writes before and after the base backup survive the cluster's loss, and VSS outlives the disk.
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
in
{
  name = "vss-server-backup";

  nodes.server =
    { config, pkgs, ... }:
    {
      imports = [ module ];
      services.lsp.vss-server.regtest = {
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

  testScript = ''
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

    # systemd-analyze scores exposure in tenths: fail on any regression.
    server.succeed("systemd-analyze security --no-pager --threshold=5 vss-regtest-postgresql.service")
    server.succeed("systemd-analyze security --no-pager --threshold=5 vss-regtest-postgresql-backup.service")
    server.succeed("systemd-analyze security --no-pager --threshold=5 vss-regtest-postgresql-backup-check.service")
  '';
}
