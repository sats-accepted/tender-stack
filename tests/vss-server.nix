# Spec 01: VSS, the module with its defaults.
{ module }:
{
  name = "vss-server";

  nodes.server =
    { config, pkgs, ... }:
    {
      imports = [ module ];
      services.lsp.vss-server.enable = true;
      services.resolved.enable = true;
      environment.systemPackages = [ pkgs.curl ] ++ config.systemd.services.vss-postgresql.path;
    };

  testScript = ''
    server.wait_for_unit("vss-server.service")
    server.wait_for_open_port(8080)

    server.succeed("curl -f http://127.0.0.1:8080/metrics")
    status = server.succeed("curl -s -o /dev/null -w '%{http_code}' -X POST http://127.0.0.1:8080/vss/getObject")
    assert status == "401", f"unsigned getObject answered {status}"

    server.succeed("journalctl -u vss-server | grep -q 'Connected to PostgreSQL plaintext backend, database vss'")
    tables = server.succeed(
        "runuser -u vss-postgresql -- psql --host=/run/vss-postgresql --dbname=vss --tuples-only --no-align "
        "--command='SELECT tableowner FROM pg_tables WHERE tablename = $$vss_db$$'"
    )
    assert tables.strip() == "vss", f"vss_db owner: {tables!r}"

    listeners = server.succeed("nsenter -t \"$(systemctl show -P MainPID vss-postgresql)\" -n ss -Hltn")
    assert listeners == "", f"PostgreSQL listens on TCP: {listeners!r}"

    # Neither unit can write /run or /dev, and both mask local resolver socket directories.
    for unit in ["vss-server", "vss-postgresql"]:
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
        if unit == "vss-server":
            status, out = server.execute(f"nsenter -t {pid} -m runuser -u vss -- ls /run/nscd 2>&1")
            assert status != 0 and "Permission denied" in out, (unit, out)

    server.wait_for_unit("systemd-resolved.service")
    server.wait_for_unit("nscd.service")
    assert server.succeed("stat -c '%U:%G' /run/systemd/resolve").strip() == "systemd-resolve:systemd-resolve"
    vss_pid = server.succeed("systemctl show -P MainPID vss-server").strip()
    server.succeed("systemctl restart nscd")
    server.succeed("systemd-tmpfiles --create")
    assert server.succeed("stat -c '%U:%G' /run/systemd/resolve").strip() == "systemd-resolve:systemd-resolve"
    server.succeed("systemctl restart systemd-resolved")
    for p in ["/run/nscd", "/run/systemd/resolve"]:
        assert server.succeed(f"nsenter -t {vss_pid} -m stat -c %a {p}").strip() == "0", p
        assert server.succeed(f"nsenter -t {vss_pid} -m ls -A {p}").strip() == "", p
    server.succeed("systemctl restart vss-server")
    server.wait_for_open_port(8080)
    server.succeed("curl -f http://127.0.0.1:8080/metrics")
    new_vss_pid = server.succeed("systemctl show -P MainPID vss-server").strip()
    for p in ["/run/nscd", "/run/systemd/resolve"]:
        assert server.succeed(f"nsenter -t {new_vss_pid} -m stat -c %a {p}").strip() == "0", p
        assert server.succeed(f"nsenter -t {new_vss_pid} -m ls -A {p}").strip() == "", p

    # A cluster initdb set to posix shared memory, as on a host whose /dev/shm
    # was writable at initdb, still starts: the command line overrides it.
    psql = "runuser -u vss-postgresql -- psql --host=/run/vss-postgresql --dbname=vss --tuples-only --no-align"
    server.succeed("echo 'dynamic_shared_memory_type = posix' >> /var/lib/vss-postgresql/*/postgresql.conf")
    server.succeed("systemctl restart vss-postgresql")
    assert server.succeed(f"{psql} --command='SHOW dynamic_shared_memory_type'").strip() == "sysv"

    server.succeed("systemctl stop vss-server vss-postgresql")
    cluster = server.succeed("ls /var/lib/vss-postgresql").strip()
    server.succeed(f"mv /var/lib/vss-postgresql/{cluster} /var/lib/vss-postgresql/older")
    server.succeed("systemctl start --no-block vss-postgresql")
    server.wait_until_succeeds("systemctl is-failed vss-postgresql", timeout=90)
    server.succeed("journalctl -u vss-postgresql | grep -q 'older/PG_VERSION holds a cluster'")
    assert server.succeed("ls /var/lib/vss-postgresql").split() == ["older"], "a new cluster appeared"
    server.succeed(f"mv /var/lib/vss-postgresql/older /var/lib/vss-postgresql/{cluster}")
    server.succeed("systemctl reset-failed vss-postgresql")
    server.succeed("systemctl start vss-server")
    server.wait_for_open_port(8080)

    # systemd-analyze scores exposure in tenths: fail on any regression.
    server.succeed("systemd-analyze security --no-pager --threshold=11 vss-server.service")
    server.succeed("systemd-analyze security --no-pager --threshold=5 vss-postgresql.service")
  '';
}
