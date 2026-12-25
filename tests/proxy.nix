# Spec 08: nginx TLS proxy VM test covering late bindAddresses, LoadCredential keys, VSS unbuffered streaming, IPv6 /64 rate limits, Esplora privacy, and direct RGS static serving.
{ module }:
{
  name = "proxy";

  nodes.server =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      bitcoind = config.services.bitcoind.regtest;
      inherit (config.services.lsp.bitcoind.regtest) rpc;
    in
    {
      imports = [ module ];

      virtualisation = {
        memorySize = 2048;
        diskSize = 4096;
      };

      systemd.services.proxy-test-certs = {
        wantedBy = [ "multi-user.target" ];
        before = [ "nginx.service" ];
        requiredBy = [ "nginx.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          install -d -m 0755 /etc/proxy-certs
          install -d -m 0700 /run/secrets
          for name in vss esplora rgs; do
            ${lib.getExe pkgs.openssl} req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
              -nodes -keyout "/run/secrets/$name.key" -out "/etc/proxy-certs/$name.crt" \
              -days 1 -subj "/CN=$name.example.test" \
              -addext "subjectAltName=DNS:$name.example.test"
            chmod 0600 "/run/secrets/$name.key"
            chmod 0644 "/etc/proxy-certs/$name.crt"
          done
        '';
      };

      services.nginx.logError = "stderr warn";

      services.lsp = {
        vss-server.regtest = {
          enable = true;
          maxRequestBodySize = 4 * 1024 * 1024;
        };
        esplora.regtest.enable = true;
        rgs.regtest = {
          enable = true;
          http.enable = false;
          peers = [ "02${lib.fixedWidthString 64 "0" ""}@127.0.0.1:9735" ];
        };
        proxy = {
          enable = true;
          bindAddresses = [
            "127.0.0.1"
            "::1"
            "192.0.2.10"
          ];
          httpRedirect = true;
          firewall.managed = false;
          acme.enable = false;
          vss.regtest = {
            enable = true;
            domain = "vss.example.test";
            sslCertificate = "/etc/proxy-certs/vss.crt";
            sslCertificateKey = "/run/secrets/vss.key";
          };
          esplora.regtest = {
            enable = true;
            domain = "esplora.example.test";
            rateLimit = "1r/m";
            burst = 1;
            sslCertificate = "/etc/proxy-certs/esplora.crt";
            sslCertificateKey = "/run/secrets/esplora.key";
          };
          rgs.regtest = {
            enable = true;
            domain = "rgs.example.test";
            sslCertificate = "/etc/proxy-certs/rgs.crt";
            sslCertificateKey = "/run/secrets/rgs.key";
          };
        };
      };

      environment.systemPackages = [
        pkgs.curl
        pkgs.iproute2
        pkgs.openssl
        (pkgs.writeShellScriptBin "bitcoin-cli-regtest" ''
          exec ${bitcoind.package}/bin/bitcoin-cli -regtest -rpcport=${toString rpc.port} -rpccookiefile=${rpc.cookieFile} "$@"
        '')
      ];
    };

  testScript = ''
    # Late-assigned bindAddress: nginx waits in proxy-await-binds (start-pre) until 192.0.2.10 appears.
    server.wait_for_unit("vss-server-regtest.service")
    server.wait_for_open_port(18080)
    server.wait_until_succeeds("test \"$(systemctl show -P SubState nginx.service)\" = start-pre", timeout=30)
    assert server.succeed("systemctl show -P SubState nginx.service").strip() == "start-pre"
    server.succeed("ip link add dummy0 type dummy && ip link set dummy0 up")
    server.succeed("ip addr add 192.0.2.10/24 dev dummy0")
    server.succeed("ip -6 addr add fd00:1::1/64 dev dummy0 nodad")
    server.succeed("ip -6 addr add fd00:1::2/64 dev dummy0 nodad")
    server.succeed("ip -6 addr add fd00:2::1/64 dev dummy0 nodad")
    server.succeed("ip -6 addr add fd00:3::1/64 dev dummy0 nodad")
    server.wait_for_unit("nginx.service")
    assert server.succeed("systemctl show -P NRestarts nginx.service").strip() == "0"
    server.wait_for_open_port(443)
    server.wait_for_open_port(80)

    # Custom 0600 root:root keys work via LoadCredential and refresh on reload without restart.
    assert server.succeed("stat -c '%a %U' /run/secrets/vss.key").strip() == "600 root"
    pid_before = server.succeed("systemctl show -P MainPID nginx.service").strip()
    serial_before = server.succeed(
        "openssl s_client -connect 127.0.0.1:443 -servername vss.example.test </dev/null 2>/dev/null "
        "| openssl x509 -noout -serial"
    ).strip()
    server.succeed(
        "openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 "
        "-nodes -keyout /run/secrets/vss.key.new -out /etc/proxy-certs/vss.crt.new "
        "-days 1 -subj '/CN=vss.example.test' "
        "-addext 'subjectAltName=DNS:vss.example.test' "
        "&& chmod 0600 /run/secrets/vss.key.new "
        "&& chmod 0644 /etc/proxy-certs/vss.crt.new"
    )
    new_serial = server.succeed("openssl x509 -in /etc/proxy-certs/vss.crt.new -noout -serial").strip()
    assert new_serial != serial_before, (serial_before, new_serial)
    server.succeed(
        "mv /run/secrets/vss.key.new /run/secrets/vss.key "
        "&& mv /etc/proxy-certs/vss.crt.new /etc/proxy-certs/vss.crt"
    )
    server.succeed("systemctl reload nginx.service")
    assert server.succeed("systemctl show -P MainPID nginx.service").strip() == pid_before
    assert server.succeed("systemctl show -P NRestarts nginx.service").strip() == "0"
    server.wait_until_succeeds(
        f"test \"$(openssl s_client -connect 127.0.0.1:443 -servername vss.example.test </dev/null 2>/dev/null "
        f"| openssl x509 -noout -serial)\" = '{new_serial}'",
        timeout=15,
    )

    # Mine one regtest block so electrs leaves IBD and answers HTTP 200.
    server.wait_until_succeeds("bitcoin-cli-regtest getblockchaininfo", timeout=60)
    server.succeed("bitcoin-cli-regtest generatetodescriptor 1 'raw(51)'")
    server.wait_until_succeeds("curl -sf http://127.0.0.1:3002/blocks/tip/height", timeout=60)

    # VSS allowlist and 10x unbuffered 2 MiB POST bodies with no nginx temp-file buffering warning.
    code = server.succeed("curl -sk -o /dev/null -w '%{http_code}' --resolve vss.example.test:443:127.0.0.1 -X POST https://vss.example.test/vss/getObject").strip()
    assert code == "401", code
    code = server.succeed("curl -sk -o /dev/null -w '%{http_code}' --resolve vss.example.test:443:127.0.0.1 https://vss.example.test/metrics").strip()
    assert code == "404", code

    nginx_conf = server.succeed(
        "systemctl show -P ExecStart nginx.service | sed -n \"s/.* -c '*\\([^' ;]*\\)'*.*/\\1/p\""
    ).strip()
    assert nginx_conf != "", "failed to extract nginx.conf path"
    assert "proxy_request_buffering off;" in server.succeed(f"cat {nginx_conf}")

    server.succeed("dd if=/dev/zero of=/tmp/body-2m bs=1048576 count=2 status=none")
    for i in range(10):
        code = server.succeed(
            "curl -sk -o /dev/null -w '%{http_code}' --resolve vss.example.test:443:127.0.0.1 "
            "-X POST --data-binary @/tmp/body-2m https://vss.example.test/vss/putObjects"
        ).strip()
        # vss-server rejects unauthenticated headers before reading the body (server/src/vss_service.rs:219-222),
        # so streaming a 2 MiB unsigned body races between 401 and nginx EPIPE -> 502 without temp-file buffering.
        assert code in ("401", "502"), (i, code)
    server.succeed("dd if=/dev/zero of=/tmp/body-5m bs=1048576 count=5 status=none")
    c413 = server.succeed(
        "curl -sk -o /dev/null -w '%{http_code}' --resolve vss.example.test:443:127.0.0.1 "
        "-X POST --data-binary @/tmp/body-5m https://vss.example.test/vss/putObjects"
    ).strip()
    assert c413 == "413", c413
    server.succeed("rm -f /tmp/body-2m /tmp/body-5m")
    server.succeed("journalctl --sync")
    nginx_journal = server.succeed("journalctl -u nginx.service --no-pager")
    assert "a client request body is buffered to a temporary file" not in nginx_journal, nginx_journal
    assert "client intended to send too large body" in nginx_journal and "/vss/putObjects" in nginx_journal, nginx_journal

    # IPv6 /64 rate limiting: fd00:1::1 and fd00:1::2 share a bucket; fd00:2::1 does not.
    c1 = server.succeed("curl -sk --interface fd00:1::1 -o /dev/null -w '%{http_code}' --resolve esplora.example.test:443:[::1] https://esplora.example.test/blocks/tip/height").strip()
    c2 = server.succeed("curl -sk --interface fd00:1::2 -o /dev/null -w '%{http_code}' --resolve esplora.example.test:443:[::1] https://esplora.example.test/blocks/tip/height").strip()
    c3 = server.succeed("curl -sk --interface fd00:1::2 -o /dev/null -w '%{http_code}' --resolve esplora.example.test:443:[::1] https://esplora.example.test/scripthash/sentinel-429").strip()
    c4 = server.succeed("curl -sk --interface fd00:2::1 -o /dev/null -w '%{http_code}' --resolve esplora.example.test:443:[::1] https://esplora.example.test/blocks/tip/height").strip()
    assert (c1, c2, c3, c4) == ("200", "200", "429", "200"), (c1, c2, c3, c4)

    # Esplora privacy across 502, port-80 301 redirect, wrong-Host, and wrong-SNI.
    server.succeed("systemctl stop esplora-regtest.service")
    c502 = server.succeed("curl -sk --interface fd00:3::1 -o /dev/null -w '%{http_code}' --resolve esplora.example.test:443:[::1] https://esplora.example.test/scripthash/sentinel-502").strip()
    assert c502 == "502", c502

    c301 = server.succeed("curl -s -D /tmp/h301 -o /tmp/b301 -w '%{http_code}' --resolve esplora.example.test:80:127.0.0.1 http://esplora.example.test/scripthash/sentinel-301").strip()
    assert c301 == "301", c301
    server.succeed("grep -iqF 'location: https://esplora.example.test/scripthash/sentinel-301' /tmp/h301")

    rc80, out80 = server.execute("curl -sS --resolve wrong.example.test:80:127.0.0.1 http://wrong.example.test/scripthash/sentinel-wrong80")
    assert rc80 == 52, (rc80, out80)
    rc_sni, out_sni = server.execute("curl -skS --resolve wrong.example.test:443:127.0.0.1 https://wrong.example.test/")
    assert rc_sni == 35, (rc_sni, out_sni)
    rc_host, out_host = server.execute("curl -skS --http1.1 --resolve esplora.example.test:443:127.0.0.1 -H 'Host: wrong.example.test' https://esplora.example.test/scripthash/sentinel-wronghost")
    assert rc_host == 56, (rc_host, out_host)
    c_h2 = server.succeed("curl -skS -o /dev/null -w '%{http_code}' --http2 --resolve esplora.example.test:443:127.0.0.1 -H 'Host: wrong.example.test' https://esplora.example.test/scripthash/sentinel-wronghost-h2").strip()
    assert c_h2 == "421", c_h2

    server.succeed("journalctl --sync")
    access_log = server.succeed("cat /var/log/nginx/access.log")
    assert "POST /vss/getObject" in access_log, access_log
    logs = server.succeed("journalctl -u nginx.service --no-pager")
    logs += server.succeed("sh -c 'cat /var/log/nginx/* 2>/dev/null || true'")
    for sentinel in ["sentinel-429", "sentinel-502", "sentinel-301", "sentinel-wrong80", "sentinel-wronghost", "sentinel-wronghost-h2"]:
        assert sentinel not in logs, f"leaked {sentinel}"

    # Direct static RGS serving (http.enable = false) over both IPv4 and IPv6.
    server.succeed("systemctl stop rgs-regtest.service")
    server.succeed("install -d -m 0750 -o rgs-regtest -g rgs-regtest /var/lib/rgs-regtest/symlinks /var/lib/rgs-regtest/symlinks/v2")
    server.succeed("printf 'LDK-SNAPSHOT-TEST' > /var/lib/rgs-regtest/symlinks/v2/0.bin && chown rgs-regtest:rgs-regtest /var/lib/rgs-regtest/symlinks/v2/0.bin && chmod 0640 /var/lib/rgs-regtest/symlinks/v2/0.bin")

    for target in ["127.0.0.1", "[::1]"]:
        body = server.succeed(f"curl -skf --resolve rgs.example.test:443:{target} https://rgs.example.test/snapshot/v2/0")
        assert body == "LDK-SNAPSHOT-TEST", (target, body)
        c404 = server.succeed(f"curl -sk -o /dev/null -w '%{{http_code}}' --resolve rgs.example.test:443:{target} https://rgs.example.test/other").strip()
        assert c404 == "404", (target, c404)
  '';
}
