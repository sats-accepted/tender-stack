# Spec: specs/architecture.md: nginx TLS proxy VM test covering late bindAddresses, LoadCredential keys and failure, proxyProtocol real-IP extraction, untrusted-proxy fallback, and non-PROXY refusal, VSS unbuffered streaming, IPv6 /64 rate limits, Esplora privacy, direct and proxied dual-endpoint RGS serving, ACME cert-check, and tender-stack status integration.
{ module, statusModule }:
let
  mkCertService =
    {
      lib,
      pkgs,
      names,
    }:
    {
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
        for name in ${lib.escapeShellArgs names}; do
          ${lib.getExe pkgs.openssl} req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -nodes -keyout "/run/secrets/$name.key" -out "/etc/proxy-certs/$name.crt" \
            -days 1 -subj "/CN=$name.example.test" \
            -addext "subjectAltName=DNS:$name.example.test"
          chmod 0600 "/run/secrets/$name.key"
          chmod 0644 "/etc/proxy-certs/$name.crt"
        done
      '';
    };
in
{
  name = "proxy";

  nodes = {
    server =
      {
        lib,
        pkgs,
        ...
      }:
      {
        imports = [ module ];

        virtualisation = {
          memorySize = 2048;
          diskSize = 4096;
        };

        systemd.services.proxy-test-certs = mkCertService {
          inherit lib pkgs;
          names = [
            "vss"
            "esplora"
            "rgs"
          ];
        };

        services.nginx.logError = "stderr warn";

        specialisation.proxiedRgs.configuration = {
          services.tender-stack.rgs.regtest.http.enable = lib.mkForce true;
          # No Lightning peer runs in this VM; keep rgs-regtest stopped during switch-to-configuration.
          systemd.services.rgs-regtest.wantedBy = lib.mkForce [ ];
        };

        services.tender-stack = {
          vss-server.regtest = {
            enable = true;
            maxRequestBodySize = 16 * 1024 * 1024;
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
              "198.51.100.2"
            ];
            httpRedirect = true;
            firewall.managed = false;
            acme.enable = false;
            proxyProtocol = {
              enable = true;
              bindAddresses = [ "198.51.100.2" ];
              trustedProxies = [ "198.51.100.1" ];
            };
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
          (pkgs.writeScriptBin "proxy-ppv2" ''
            #!${pkgs.python3}/bin/python3
            import ipaddress, socket, ssl, struct, sys

            bind_src, target, host, method, path, client_ip = sys.argv[1:7]
            src = ipaddress.ip_address(client_ip)
            dst = ipaddress.ip_address(target if src.version == 4 else "fd00::2")
            fam = 0x11 if src.version == 4 else 0x21
            payload = src.packed + dst.packed + struct.pack("!HH", 54321, 443)
            hdr = b"\r\n\r\n\x00\r\nQUIT\n" + bytes([0x21, fam]) + struct.pack("!H", len(payload)) + payload

            raw = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            raw.settimeout(10)
            raw.bind((bind_src, 0))
            raw.connect((target, 443))
            raw.sendall(hdr)

            ctx = ssl.create_default_context()
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
            with ctx.wrap_socket(raw, server_hostname=host) as tls:
                tls.sendall(f"{method} {path} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n".encode())
                status_line = tls.recv(4096).split(b"\r\n", 1)[0].decode()
            print(status_line.split()[1])
          '')
        ];
      };

    status =
      {
        pkgs,
        ...
      }:
      {
        imports = [
          module
          statusModule
        ];

        virtualisation = {
          memorySize = 1024;
          diskSize = 2048;
        };

        # Default Let's Encrypt URL would stall offline on DNS timeouts.
        security.acme.certs."vss.example.test".server = "https://127.0.0.1:1/directory";

        services.tender-stack = {
          status.enable = true;
          vss-server.regtest = {
            enable = true;
            maxRequestBodySize = 16 * 1024 * 1024;
          };
          proxy = {
            enable = true;
            bindAddresses = [ "127.0.0.1" ];
            httpRedirect = false;
            firewall.managed = false;
            acme = {
              enable = true;
              email = "ops@example.test";
              acceptTerms = true;
              dnsProvider = "cloudflare";
              certCheckMinValidDays = 14;
              certCheckGraceSeconds = 60;
            };
            vss.regtest = {
              enable = true;
              domain = "vss.example.test";
            };
          };
        };

        environment.systemPackages = [ pkgs.openssl ];
      };
  };

  testScript = ''
    # Late-assigned bindAddress: nginx waits in proxy-await-binds (start-pre) until 192.0.2.10 appears.
    server.wait_for_unit("vss-server-regtest.service")
    server.wait_for_open_port(18080)
    server.wait_until_succeeds("test \"$(systemctl show -P SubState nginx.service)\" = start-pre", timeout=30)
    assert server.succeed("systemctl show -P SubState nginx.service").strip() == "start-pre"
    server.succeed("ip link add dummy0 type dummy && ip link set dummy0 up")
    server.succeed("ip addr add 192.0.2.10/24 dev dummy0")
    server.succeed("ip addr add 198.51.100.2/24 dev dummy0")
    server.succeed("ip addr add 198.51.100.1/24 dev dummy0")
    server.succeed("ip addr add 198.51.100.99/24 dev dummy0")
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
    for route in ["getLease", "acquireLease", "renewLease", "releaseLease"]:
        code = server.succeed(
            f"curl -sk -o /dev/null -w '%{{http_code}}' --resolve vss.example.test:443:127.0.0.1 "
            f"-X POST https://vss.example.test/vss/{route}"
        ).strip()
        assert code == "401", (route, code)
        code = server.succeed(
            f"curl -sk -D /tmp/h405 -o /dev/null -w '%{{http_code}}' --resolve vss.example.test:443:127.0.0.1 "
            f"https://vss.example.test/vss/{route}"
        ).strip()
        assert code == "405", (route, code)
        server.succeed("grep -iqE '^allow: *POST\r?$' /tmp/h405")
    server.succeed("rm -f /tmp/h405")
    for blocked in ["/vss/unknown", "/metrics"]:
        code = server.succeed(
            f"curl -sk -o /dev/null -w '%{{http_code}}' --resolve vss.example.test:443:127.0.0.1 "
            f"https://vss.example.test{blocked}"
        ).strip()
        assert code == "404", (blocked, code)

    nginx_conf = server.succeed(
        "systemctl show -P ExecStart nginx.service | sed -n \"s/.* -c '*\\([^' ;]*\\)'*.*/\\1/p\""
    ).strip()
    assert nginx_conf != "", "failed to extract nginx.conf path"
    nginx_conf_text = server.succeed(f"cat {nginx_conf}")
    assert "proxy_request_buffering off;" in nginx_conf_text
    assert "client_max_body_size 16777216;" in nginx_conf_text
    vss_env = server.succeed("systemctl show -P Environment vss-server-regtest.service")
    assert "VSS_MAX_REQUEST_BODY_SIZE=16777216" in vss_env, vss_env

    server.succeed("dd if=/dev/zero of=/tmp/body-2m bs=1048576 count=2 status=none")
    for i in range(10):
        code = server.succeed(
            "curl -sk -o /dev/null -w '%{http_code}' --resolve vss.example.test:443:127.0.0.1 "
            "-X POST --data-binary @/tmp/body-2m https://vss.example.test/vss/putObjects"
        ).strip()
        # vss-server rejects unauthenticated headers before reading the body (server/src/vss_service.rs:381-384),
        # so streaming a 2 MiB unsigned body races between 401 and nginx EPIPE -> 502 without temp-file buffering.
        assert code in ("401", "502"), (i, code)
    server.succeed("dd if=/dev/zero of=/tmp/body-5m bs=1048576 count=5 status=none")
    c5m = server.succeed(
        "curl -sk -o /dev/null -w '%{http_code}' --resolve vss.example.test:443:127.0.0.1 "
        "-X POST --data-binary @/tmp/body-5m https://vss.example.test/vss/putObjects"
    ).strip()
    assert c5m in ("401", "502"), c5m
    server.succeed("dd if=/dev/zero of=/tmp/body-17m bs=1048576 count=17 status=none")
    c413 = server.succeed(
        "curl -sk -o /dev/null -w '%{http_code}' --resolve vss.example.test:443:127.0.0.1 "
        "-X POST --data-binary @/tmp/body-17m https://vss.example.test/vss/putObjects"
    ).strip()
    assert c413 == "413", c413
    server.succeed("rm -f /tmp/body-2m /tmp/body-5m /tmp/body-17m")
    server.succeed("journalctl --sync")
    nginx_journal = server.succeed("journalctl -u nginx.service --no-pager")
    assert "a client request body is buffered to a temporary file" not in nginx_journal, nginx_journal
    assert "client intended to send too large body" in nginx_journal and "/vss/putObjects" in nginx_journal, nginx_journal

    # One curl process: per-request spawns let the 10r/s refill mask a low burst.
    burst_codes = server.succeed(
        "curl -sk --interface fd00:3::1 -o /dev/null -w '%{http_code}\\n' "
        "--resolve vss.example.test:443:[::1] -X POST "
        "'https://vss.example.test/vss/getObject?[1-40]'"
    ).splitlines()
    assert burst_codes == ["401"] * 40, burst_codes

    # IPv6 /64 rate limiting: fd00:1::1 and fd00:1::2 share a bucket; fd00:2::1 does not.
    c1 = server.succeed("curl -sk --interface fd00:1::1 -o /dev/null -w '%{http_code}' --resolve esplora.example.test:443:[::1] https://esplora.example.test/blocks/tip/height").strip()
    c2 = server.succeed("curl -sk --interface fd00:1::2 -o /dev/null -w '%{http_code}' --resolve esplora.example.test:443:[::1] https://esplora.example.test/blocks/tip/height").strip()
    c3 = server.succeed("curl -sk --interface fd00:1::2 -o /dev/null -w '%{http_code}' --resolve esplora.example.test:443:[::1] https://esplora.example.test/scripthash/sentinel-429").strip()
    c4 = server.succeed("curl -sk --interface fd00:2::1 -o /dev/null -w '%{http_code}' --resolve esplora.example.test:443:[::1] https://esplora.example.test/blocks/tip/height").strip()
    assert (c1, c2, c3, c4) == ("200", "200", "429", "200"), (c1, c2, c3, c4)

    rc_plain_pp, out_plain_pp = server.execute(
        "curl -skS --resolve esplora.example.test:443:198.51.100.2 https://esplora.example.test/blocks/tip/height"
    )
    assert rc_plain_pp in (35, 52, 56), (rc_plain_pp, out_plain_pp)

    def ppv2(bind_src, host, method, path, client_ip):
        return server.succeed(
            f"proxy-ppv2 {bind_src} 198.51.100.2 {host} {method} {path} {client_ip}"
        ).strip()

    assert ppv2("198.51.100.1", "esplora.example.test", "GET", "/blocks/tip/height", "203.0.113.10") == "200"
    assert ppv2("198.51.100.1", "esplora.example.test", "GET", "/blocks/tip/height", "203.0.113.10") == "200"
    assert ppv2("198.51.100.1", "esplora.example.test", "GET", "/scripthash/sentinel-pp-429", "203.0.113.10") == "429"
    assert ppv2("198.51.100.1", "esplora.example.test", "GET", "/blocks/tip/height", "203.0.113.11") == "200"

    assert ppv2("198.51.100.1", "esplora.example.test", "GET", "/blocks/tip/height", "2001:db8:1::1") == "200"
    assert ppv2("198.51.100.1", "esplora.example.test", "GET", "/blocks/tip/height", "2001:db8:1::2") == "200"
    assert ppv2("198.51.100.1", "esplora.example.test", "GET", "/blocks/tip/height", "2001:db8:1::2") == "429"
    assert ppv2("198.51.100.1", "esplora.example.test", "GET", "/blocks/tip/height", "2001:db8:2::1") == "200"

    assert ppv2("198.51.100.99", "esplora.example.test", "GET", "/blocks/tip/height", "203.0.113.51") == "200"
    assert ppv2("198.51.100.99", "esplora.example.test", "GET", "/blocks/tip/height", "203.0.113.52") == "200"
    assert ppv2("198.51.100.99", "esplora.example.test", "GET", "/blocks/tip/height", "203.0.113.53") == "429"

    assert ppv2("198.51.100.1", "vss.example.test", "POST", "/vss/getObject", "203.0.113.77") == "401"
    assert ppv2("198.51.100.99", "vss.example.test", "POST", "/vss/getObject", "203.0.113.88") == "401"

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
    assert "203.0.113.77 " in access_log, access_log
    assert "198.51.100.99 " in access_log, access_log
    assert "203.0.113.88" not in access_log, access_log
    logs = server.succeed("journalctl -u nginx.service --no-pager")
    logs += server.succeed("sh -c 'cat /var/log/nginx/* 2>/dev/null || true'")
    for sentinel in ["sentinel-429", "sentinel-pp-429", "sentinel-502", "sentinel-301", "sentinel-wrong80", "sentinel-wronghost", "sentinel-wronghost-h2"]:
        assert sentinel not in logs, f"leaked {sentinel}"

    server.succeed("systemctl stop rgs-regtest.service")
    snap_name = "snapshot__calculated-at:1700000000__range:full-scope__previous-sync:0.lngossip"
    server.succeed(
        "install -d -m 0750 -o rgs-regtest -g rgs-regtest "
        "/var/lib/rgs-regtest/snapshots /var/lib/rgs-regtest/snapshots/v2 /var/lib/rgs-regtest/snapshots/v2/pruned "
        "/var/lib/rgs-regtest/symlinks /var/lib/rgs-regtest/symlinks/v2 /var/lib/rgs-regtest/symlinks/v2/pruned"
    )
    server.succeed(
        f"printf 'LDK-UNPRUNED' > /var/lib/rgs-regtest/snapshots/v2/{snap_name} "
        f"&& chown rgs-regtest:rgs-regtest /var/lib/rgs-regtest/snapshots/v2/{snap_name} "
        f"&& chmod 0640 /var/lib/rgs-regtest/snapshots/v2/{snap_name} "
        f"&& ln -sfn ../../snapshots/v2/{snap_name} /var/lib/rgs-regtest/symlinks/v2/0.bin "
        f"&& chown -h rgs-regtest:rgs-regtest /var/lib/rgs-regtest/symlinks/v2/0.bin "
        f"&& printf 'LDK-PRUNED' > /var/lib/rgs-regtest/snapshots/v2/pruned/{snap_name} "
        f"&& chown rgs-regtest:rgs-regtest /var/lib/rgs-regtest/snapshots/v2/pruned/{snap_name} "
        f"&& chmod 0640 /var/lib/rgs-regtest/snapshots/v2/pruned/{snap_name} "
        f"&& ln -sfn ../../../snapshots/v2/pruned/{snap_name} /var/lib/rgs-regtest/symlinks/v2/pruned/0.bin "
        f"&& chown -h rgs-regtest:rgs-regtest /var/lib/rgs-regtest/symlinks/v2/pruned/0.bin"
    )

    blocked_rgs_paths = [
        "/other",
        "/snapshot/v2/12345678901",
        "/snapshot/v2/pruned/12345678901",
        "/snapshot/v2/0.bin",
        "/snapshot/v2/pruned/0.bin",
        "/snapshot/v2/pruned/",
        "/snapshot/v2/pruned/pruned/0",
        "/snapshot_stats.json",
    ]
    for target in ["127.0.0.1", "[::1]"]:
        for ts in ["0", "1", "1700000000"]:
            body = server.succeed(f"curl -skf --resolve rgs.example.test:443:{target} https://rgs.example.test/snapshot/v2/{ts}")
            assert body == "LDK-UNPRUNED", (target, ts, body)
        for ts in ["0", "1700000000"]:
            pruned_body = server.succeed(f"curl -skf --resolve rgs.example.test:443:{target} https://rgs.example.test/snapshot/v2/pruned/{ts}")
            assert pruned_body == "LDK-PRUNED", (target, ts, pruned_body)
        for path in blocked_rgs_paths:
            c404 = server.succeed(f"curl -sk -o /dev/null -w '%{{http_code}}' --resolve rgs.example.test:443:{target} https://rgs.example.test{path}").strip()
            assert c404 == "404", (target, path, c404)

    # Removing v2/pruned/0.bin returns 404 on /pruned/0 and /pruned/<ts> while /v2/0 and /v2/<ts> stay 200.
    server.succeed("mv /var/lib/rgs-regtest/symlinks/v2/pruned/0.bin /var/lib/rgs-regtest/symlinks/v2/pruned/0.bin.bak")
    for ts in ["0", "1700000000"]:
        c404 = server.succeed(f"curl -sk -o /dev/null -w '%{{http_code}}' --resolve rgs.example.test:443:127.0.0.1 https://rgs.example.test/snapshot/v2/pruned/{ts}").strip()
        assert c404 == "404", (ts, c404)
    body = server.succeed("curl -skf --resolve rgs.example.test:443:127.0.0.1 https://rgs.example.test/snapshot/v2/1700000000")
    assert body == "LDK-UNPRUNED", body
    server.succeed("mv /var/lib/rgs-regtest/symlinks/v2/pruned/0.bin.bak /var/lib/rgs-regtest/symlinks/v2/pruned/0.bin")

    # Proxied RGS mode (rgs.regtest.http.enable = true): nginx forwards both endpoints to rgs-regtest-http.
    base_server_system = server.succeed("readlink -f /run/current-system").strip()
    server.succeed(f"{base_server_system}/specialisation/proxiedRgs/bin/switch-to-configuration switch")
    server.succeed("systemctl stop rgs-regtest.service")
    server.wait_for_unit("rgs-regtest-http.service")
    server.wait_for_open_port(18011)
    server.wait_for_unit("nginx.service")
    server.wait_for_open_port(443)
    assert "rgs-regtest" not in server.succeed("systemctl show -P SupplementaryGroups nginx.service")
    for target in ["127.0.0.1", "[::1]"]:
        for ts in ["0", "1", "1700000000"]:
            body = server.succeed(f"curl -skf --resolve rgs.example.test:443:{target} https://rgs.example.test/snapshot/v2/{ts}")
            assert body == "LDK-UNPRUNED", ("proxied", target, ts, body)
        for ts in ["0", "1700000000"]:
            pruned_body = server.succeed(f"curl -skf --resolve rgs.example.test:443:{target} https://rgs.example.test/snapshot/v2/pruned/{ts}")
            assert pruned_body == "LDK-PRUNED", ("proxied", target, ts, pruned_body)
        for path in blocked_rgs_paths:
            c404 = server.succeed(f"curl -sk -o /dev/null -w '%{{http_code}}' --resolve rgs.example.test:443:{target} https://rgs.example.test{path}").strip()
            assert c404 == "404", ("proxied", target, path, c404)
    server.wait_until_succeeds("journalctl -u rgs-regtest-http | grep -q '\"GET /snapshot/v2/pruned/0 HTTP/1.1\" 200'")
    server.succeed("mv /var/lib/rgs-regtest/symlinks/v2/pruned/0.bin /var/lib/rgs-regtest/symlinks/v2/pruned/0.bin.bak")
    for ts in ["0", "1700000000"]:
        c404 = server.succeed(f"curl -sk -o /dev/null -w '%{{http_code}}' --resolve rgs.example.test:443:127.0.0.1 https://rgs.example.test/snapshot/v2/pruned/{ts}").strip()
        assert c404 == "404", ("proxied-missing", ts, c404)
    body = server.succeed("curl -skf --resolve rgs.example.test:443:127.0.0.1 https://rgs.example.test/snapshot/v2/1700000000")
    assert body == "LDK-UNPRUNED", ("proxied-missing", body)

    server.succeed("systemctl stop nginx.service")
    cursor = server.succeed("journalctl -n0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
    server.succeed("mv /run/secrets/vss.key /run/secrets/vss.key.missing")
    rc_start, out_start = server.execute("systemctl start nginx.service")
    assert rc_start != 0, (rc_start, out_start)
    active_state = server.succeed("systemctl show -P ActiveState nginx.service").strip()
    assert active_state in ("failed", "activating"), active_state
    assert server.succeed("systemctl show -P Result nginx.service").strip() == "exit-code"
    server.succeed("journalctl --sync")
    fail_journal = server.succeed(f"journalctl -u nginx.service --after-cursor='{cursor}' --no-pager")
    assert "Failed to set up credentials: No such file or directory" in fail_journal, fail_journal
    assert "status=243/CREDENTIALS" in fail_journal, fail_journal
    server.succeed("systemctl stop nginx.service")
    server.succeed("mv /run/secrets/vss.key.missing /run/secrets/vss.key")
    server.succeed("systemctl start nginx.service")
    server.wait_for_unit("nginx.service")
    server.wait_for_open_port(443)
    code = server.succeed("curl -sk -o /dev/null -w '%{http_code}' --resolve vss.example.test:443:127.0.0.1 -X POST https://vss.example.test/vss/getObject").strip()
    assert code == "401", code

    import json

    def status_report(expected_rc):
        rc, out = status.execute("tender-stack status --json --check")
        assert rc == expected_rc, (rc, out)
        return json.loads(out)

    status.wait_for_unit("vss-server-regtest.service")
    status.wait_for_unit("nginx.service")
    status.wait_for_unit("tender-stack-proxy-cert-check.timer")
    status.succeed("systemd-analyze security --threshold=2 tender-stack-proxy-cert-check.service")

    assert "minica" in status.succeed("openssl x509 -in /var/lib/acme/vss.example.test/cert.pem -noout -issuer").lower()

    status.succeed("touch /var/lib/acme/vss.example.test/cert.pem")
    status.succeed("systemctl start tender-stack-proxy-cert-check.service")
    within_grace = status_report(0)
    assert within_grace["healthy"] is True, within_grace
    cert_check = next(c for c in within_grace["checks"] if c["unit"] == "tender-stack-proxy-cert-check.service")
    assert cert_check["timer"] == "tender-stack-proxy-cert-check.timer" and cert_check["healthy"] is True, cert_check

    status.succeed("touch -d '2 minutes ago' /var/lib/acme/vss.example.test/cert.pem")
    cursor_minica = status.succeed("journalctl -n0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
    rc_minica, _ = status.execute("systemctl start tender-stack-proxy-cert-check.service")
    assert rc_minica != 0, rc_minica
    status.succeed("journalctl --sync")
    minica_log = status.succeed(
        f"journalctl -u tender-stack-proxy-cert-check.service --after-cursor='{cursor_minica}' --no-pager"
    )
    assert "still a minica placeholder" in minica_log, minica_log
    minica_bad = status_report(1)
    assert minica_bad["healthy"] is False, minica_bad
    cert_fail = next(c for c in minica_bad["checks"] if c["unit"] == "tender-stack-proxy-cert-check.service")
    assert cert_fail["healthy"] is False and cert_fail["reason"] == "failed", cert_fail

    status.succeed(
        "touch /var/lib/acme/vss.example.test/acme-success "
        "&& openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 "
        "-nodes -keyout /var/lib/acme/vss.example.test/key.pem "
        "-out /var/lib/acme/vss.example.test/fullchain.pem "
        "-days 1 -subj '/CN=vss.example.test' "
        "&& ln -sf fullchain.pem /var/lib/acme/vss.example.test/cert.pem "
        "&& chown -h acme:nginx /var/lib/acme/vss.example.test/key.pem /var/lib/acme/vss.example.test/fullchain.pem /var/lib/acme/vss.example.test/cert.pem "
        "&& chmod 0640 /var/lib/acme/vss.example.test/key.pem /var/lib/acme/vss.example.test/fullchain.pem"
    )
    cursor_exp = status.succeed("journalctl -n0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
    rc_expiring, _ = status.execute("systemctl start tender-stack-proxy-cert-check.service")
    assert rc_expiring != 0, rc_expiring
    status.succeed("journalctl --sync")
    exp_log = status.succeed(
        f"journalctl -u tender-stack-proxy-cert-check.service --after-cursor='{cursor_exp}' --no-pager"
    )
    assert "expires within 14d" in exp_log, exp_log
    expiring_bad = status_report(1)
    assert expiring_bad["healthy"] is False, expiring_bad
    cert_exp = next(c for c in expiring_bad["checks"] if c["unit"] == "tender-stack-proxy-cert-check.service")
    assert cert_exp["healthy"] is False and cert_exp["reason"] == "failed", cert_exp

    status.succeed(
        "openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 "
        "-nodes -keyout /var/lib/acme/vss.example.test/key.pem "
        "-out /var/lib/acme/vss.example.test/fullchain.pem "
        "-days 30 -subj '/CN=vss.example.test' "
        "&& ln -sf fullchain.pem /var/lib/acme/vss.example.test/cert.pem "
        "&& chown -h acme:nginx /var/lib/acme/vss.example.test/key.pem /var/lib/acme/vss.example.test/fullchain.pem /var/lib/acme/vss.example.test/cert.pem "
        "&& chmod 0640 /var/lib/acme/vss.example.test/key.pem /var/lib/acme/vss.example.test/fullchain.pem "
        "&& systemctl reload nginx.service"
    )
    status.succeed("systemctl start tender-stack-proxy-cert-check.service")
    healthy = status_report(0)
    assert healthy["healthy"] is True, healthy
    nginx_entry = next(u for u in healthy["units"] if u["unit"] == "nginx.service")
    assert nginx_entry["healthy"] is True and nginx_entry["active_state"] == "active", nginx_entry
    cert_ok = next(c for c in healthy["checks"] if c["unit"] == "tender-stack-proxy-cert-check.service")
    assert cert_ok["healthy"] is True, cert_ok

    status.succeed("systemctl stop nginx.service")
    rc_req, _ = status.execute("systemctl start tender-stack-proxy-cert-check.service")
    assert rc_req != 0, rc_req
    assert status.succeed("systemctl show -P ActiveState nginx.service").strip() == "inactive"
    unhealthy = status_report(1)
    assert unhealthy["healthy"] is False, unhealthy
    nginx_down = next(u for u in unhealthy["units"] if u["unit"] == "nginx.service")
    assert nginx_down["healthy"] is False and nginx_down["reason"] == "not_active", nginx_down

    status.succeed("systemctl start nginx.service")
    status.wait_for_unit("nginx.service")
    recovered = status_report(0)
    assert recovered["healthy"] is True, recovered
    nginx_up = next(u for u in recovered["units"] if u["unit"] == "nginx.service")
    assert nginx_up["healthy"] is True and nginx_up["active_state"] == "active", nginx_up
  '';
}
