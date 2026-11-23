# The module with its defaults: vss-server on loopback, its PostgreSQL on a socket alone.
{ module }:
{
  name = "vss-server";

  nodes.server =
    { config, pkgs, ... }:
    {
      imports = [ module ];
      services.vss-server.enable = true;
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
