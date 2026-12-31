# Spec: specs/architecture.md: multi-VM HTTPS ingress relay test covering runtime keygen under networkd, end-to-end TLS without relay MITM, strict SNI rejection, real client IPv4/IPv6 rate limiting over PROXY v2, bidirectional nftables isolation and off-tunnel PROXY-drop proof, constrained MTU transfer, relay no-logging privacy, production handshake-age and status checks, HAProxy reload, and systemd hardening.
{ module }:
let
  # Trivial zero-entropy test-only Curve25519 keys for deterministic multi-VM pairing after verifying runtime keygen.
  vpsPriv = "CAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEA=";
  vpsPub = "QiyOemIn17yhNQs+K7cnn3iXuHu2hUt4PGDoAxGuMHk=";
  originPriv = "EAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEA=";
  originPub = "jSD4x7v7mvPaTvUy7UTvxozmQrxdDFyx17kblsdO3wI=";
  peer2Priv = "GAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEA=";
  peer2Pub = "rosEb5bLWEHIb9i2PT1iZbIJ36DfZr2qQrep/Fl3lSM=";

  # BIP39 test vector (entropy 0x00 x32) and its derived LDK node_id so rgs-regtest stays connected to a live local peer.
  lspMnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon art";
  lspId = "032713c3f0458d32aa5eeacb5b86e52e9ff64fc96bad34842598f2f909cd337071";
in
{
  name = "relay-https";

  nodes = {
    vps =
      { pkgs, ... }:
      {
        imports = [ module ];

        virtualisation = {
          vlans = [
            1
            2
          ];
          memorySize = 768;
          diskSize = 2048;
        };

        networking = {
          useDHCP = false;
          interfaces = {
            eth1 = {
              ipv4.addresses = [
                {
                  address = "198.51.100.1";
                  prefixLength = 24;
                }
              ];
              ipv6.addresses = [
                {
                  address = "fd00:1::ff";
                  prefixLength = 64;
                }
                {
                  address = "fd00:2::ff";
                  prefixLength = 64;
                }
              ];
            };
            eth2 = {
              mtu = 1420;
              ipv4.addresses = [
                {
                  address = "192.0.2.1";
                  prefixLength = 24;
                }
              ];
            };
          };
        };

        boot.kernel.sysctl."net.ipv4.ip_forward" = 1;

        services = {
          openssh.enable = true;
          tender-stack = {
            status.enable = true;
            relay = {
              enable = true;
              enableIPv6 = true;
              https = {
                maxConns = 64;
                maxConnsPerIp = 4;
                connRatePer10s = 40;
                inspectDelay = 3;
              };
              firewall.interfaces = [
                "eth1"
                "eth2"
              ];
              tunnels = {
                origin = {
                  publicKey = originPub;
                  address = "10.100.0.2";
                  sniNames = [
                    "vss.example.test"
                    "esplora.example.test"
                    "rgs.example.test"
                  ];
                };
                peer2 = {
                  publicKey = peer2Pub;
                  address = "10.100.0.3";
                  sniNames = [ "peer2.example.test" ];
                };
              };
            };
          };
        };

        environment.systemPackages = [
          pkgs.iproute2
          pkgs.nftables
          pkgs.python3
          pkgs.tcpdump
        ];
      };

    origin =
      {
        lib,
        pkgs,
        ...
      }:
      {
        imports = [ module ];

        virtualisation = {
          vlans = [
            2
            3
          ];
          memorySize = 2048;
          diskSize = 4096;
        };

        networking = {
          useDHCP = false;
          useNetworkd = true;
          interfaces = {
            eth1 = {
              mtu = 1420;
              ipv4.addresses = [
                {
                  address = "192.0.2.2";
                  prefixLength = 24;
                }
              ];
            };
            eth2.ipv4.addresses = [
              {
                address = "203.0.113.1";
                prefixLength = 24;
              }
            ];
          };
        };

        boot.kernel.sysctl."net.ipv4.ip_forward" = 1;

        systemd = {
          tmpfiles.rules = [
            "d /var/lib/ldk-server-regtest 0700 ldk-server-regtest ldk-server-regtest - -"
            "f /var/lib/ldk-server-regtest/keys_mnemonic 0600 ldk-server-regtest ldk-server-regtest - ${lspMnemonic}"
          ];
          services.proxy-test-certs = {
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
                  -days 30 -subj "/CN=$name.example.test" \
                  -addext "subjectAltName=DNS:$name.example.test"
                chmod 0600 "/run/secrets/$name.key"
                chmod 0644 "/etc/proxy-certs/$name.crt"
              done
            '';
          };
        };

        services = {
          openssh.enable = true;
          nginx.logError = "stderr warn";
          tender-stack = {
            status.enable = true;
            vss-server.regtest = {
              enable = true;
              maxRequestBodySize = 4 * 1024 * 1024;
            };
            esplora.regtest.enable = true;
            ldk-server.regtest.enable = true;
            rgs.regtest = {
              enable = true;
              http.enable = false;
              peers = [ "${lspId}@127.0.0.1:19735" ];
            };
            relay-client = {
              enable = true;
              endpoint = "192.0.2.1:51820";
              serverPublicKey = vpsPub;
              serverAddress = "10.100.0.1";
              address = "10.100.0.2";
              allowedTCPPorts = [ 443 ];
              healthCheck = {
                maxHandshakeAge = 300;
                graceSeconds = 90;
              };
            };
            proxy = {
              enable = true;
              bindAddresses = [
                "127.0.0.1"
                "203.0.113.1"
                "10.100.0.2"
              ];
              firewall.interfaces = [
                "wg-relay"
                "eth2"
              ];
              httpRedirect = false;
              acme.enable = false;
              proxyProtocol = {
                enable = true;
                bindAddresses = [ "10.100.0.2" ];
                trustedProxies = [ "10.100.0.1" ];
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
        };

        environment.systemPackages = [
          pkgs.curl
          pkgs.nftables
          pkgs.openssl
          pkgs.python3
        ];
      };

    peer2 =
      { lib, pkgs, ... }:
      {
        imports = [ module ];

        virtualisation = {
          vlans = [ 2 ];
          memorySize = 384;
          diskSize = 1024;
        };

        networking = {
          useDHCP = false;
          interfaces.eth1 = {
            mtu = 1420;
            ipv4.addresses = [
              {
                address = "192.0.2.3";
                prefixLength = 24;
              }
            ];
          };
          firewall.interfaces.wg-relay.allowedTCPPorts = [ 443 ];
        };

        systemd.services = {
          peer2-wg-key = {
            before = [ "tender-stack-relay-client-wg.service" ];
            requiredBy = [ "tender-stack-relay-client-wg.service" ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
            };
            script = ''
              install -d -m 0700 /run/secrets
              printf '%s\n' ${lib.escapeShellArg peer2Priv} > /run/secrets/peer2-wg.key
              chmod 0600 /run/secrets/peer2-wg.key
            '';
          };
          peer2-echo = {
            wantedBy = [ "multi-user.target" ];
            after = [ "tender-stack-relay-client-wg.service" ];
            serviceConfig.ExecStart = pkgs.writers.writePython3 "peer2-echo" { } ''
              import socket

              s = socket.socket()
              s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
              s.bind(("0.0.0.0", 443))
              s.listen(8)
              while True:
                  c, _ = s.accept()
                  c.sendall(b"PEER2-OK\n")
                  c.close()
            '';
          };
        };

        services.tender-stack.relay-client = {
          enable = true;
          endpoint = "192.0.2.1:51820";
          serverPublicKey = vpsPub;
          serverAddress = "10.100.0.1";
          address = "10.100.0.3";
          allowedTCPPorts = [ 443 ];
          privateKeyFile = "/run/secrets/peer2-wg.key";
        };
      };

    lanvictim =
      { pkgs, ... }:
      {
        virtualisation = {
          vlans = [ 3 ];
          memorySize = 384;
          diskSize = 1024;
        };

        networking = {
          useDHCP = false;
          interfaces.eth1 = {
            ipv4 = {
              addresses = [
                {
                  address = "203.0.113.10";
                  prefixLength = 24;
                }
              ];
              routes = [
                {
                  address = "10.100.0.0";
                  prefixLength = 24;
                  via = "203.0.113.1";
                }
              ];
            };
          };
          firewall.allowedTCPPorts = [ 8080 ];
        };

        systemd.services.lanvictim-echo = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = pkgs.writers.writePython3 "lanvictim-echo" { } ''
            import socket

            s = socket.socket()
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind(("0.0.0.0", 8080))
            s.listen(8)
            while True:
                c, _ = s.accept()
                c.sendall(b"LAN-OK\n")
                c.close()
          '';
        };
      };

    client =
      { pkgs, ... }:
      {
        virtualisation = {
          vlans = [ 1 ];
          memorySize = 512;
          diskSize = 1024;
        };

        networking = {
          useDHCP = false;
          interfaces.eth1 = {
            ipv4.addresses = [
              {
                address = "198.51.100.10";
                prefixLength = 24;
              }
              {
                address = "198.51.100.20";
                prefixLength = 24;
              }
            ];
            ipv6.addresses = [
              {
                address = "fd00:1::1";
                prefixLength = 64;
              }
              {
                address = "fd00:1::2";
                prefixLength = 64;
              }
              {
                address = "fd00:2::1";
                prefixLength = 64;
              }
            ];
          };
        };

        environment.systemPackages = [
          pkgs.curl
          pkgs.openssl
          pkgs.python3
        ];
      };
  };

  testScript = ''
    import json
    import re
    import shlex
    import time

    def security_score(node, unit):
        out = node.succeed(f"systemd-analyze security --no-pager {unit}")
        m = re.search(r"Overall exposure level for .*?: ([0-9.]+)", out)
        assert m, out
        score = float(m.group(1))
        print(f"SECURITY_SCORE {node.name} {unit} {score}")
        return score

    def tcp_probe(node, dst, port, src=None, timeout=2.0):
        bind_line = f"s.bind(({src!r}, 0))" if src else ""
        code = f"""
    import socket, sys
    fam = socket.AF_INET6 if ':' in {dst!r} else socket.AF_INET
    s = socket.socket(fam, socket.SOCK_STREAM)
    s.settimeout({timeout})
    {bind_line}
    try:
        s.connect(({dst!r}, {port}))
        s.close()
        sys.exit(0)
    except Exception:
        sys.exit(1)
    """
        rc, _ = node.execute(f"python3 -c {shlex.quote(code)}")
        return rc == 0

    def status_report(node, expected_rc):
        rc, out = node.execute("tender-stack status --json --check")
        assert rc == expected_rc, (node.name, rc, out)
        return json.loads(out)

    start_all()
    vps.wait_for_unit("tender-stack-relay-key.service")
    vps.wait_for_unit("tender-stack-relay-wg.service")
    vps.wait_for_unit("haproxy.service")
    vps.wait_for_unit("sshd.service")
    vps.wait_for_open_port(443)

    origin.wait_for_unit("tender-stack-relay-client-key.service")
    origin.wait_for_unit("tender-stack-relay-client-wg.service")
    origin.wait_for_unit("tender-stack-relay-client-check.timer")
    origin.wait_for_unit("vss-server-regtest.service")
    origin.wait_for_unit("nginx.service")
    origin.wait_for_unit("sshd.service")

    peer2.wait_for_unit("tender-stack-relay-client-wg.service")
    peer2.wait_for_unit("peer2-echo.service")
    lanvictim.wait_for_unit("lanvictim-echo.service")
    client.wait_for_unit("multi-user.target")

    with subtest("runtime atomic keygen, useNetworkd coexistence, pubkey helpers, and systemd security scores"):
        for node, unit_base, helper, expected_alias in [
            (vps, "tender-stack-relay", "tender-stack-relay-pubkey", "tender-stack-relay"),
            (origin, "tender-stack-relay-client", "tender-stack-relay-client-pubkey", "tender-stack-relay-client"),
        ]:
            key_path = f"/var/lib/{unit_base}/wireguard.key"
            assert node.succeed(f"stat -L -c '%a' /var/lib/{unit_base}").strip() == "700"
            assert node.succeed(f"stat -L -c '%a' {key_path}").strip() == "600"
            gen_pub = node.succeed(helper).strip()
            assert re.fullmatch(r"[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=", gen_pub), gen_pub
            rc_nobody, out_nobody = node.execute(f"runuser -u nobody -- {helper} 2>&1")
            assert rc_nobody != 0 and "run as root" in out_nobody, (rc_nobody, out_nobody)
            node.succeed(f"systemctl restart {unit_base}-key.service")
            node.wait_for_unit(f"{unit_base}-wg.service")
            assert node.succeed(helper).strip() == gen_pub, "keygen overwrote existing key"
            link_json = json.loads(node.succeed("ip -j -d link show dev wg-relay"))[0]
            assert link_json["mtu"] == 1280, link_json
            assert link_json["linkinfo"]["info_kind"] == "wireguard", link_json
            assert link_json["ifalias"] == expected_alias, link_json

        net_out = origin.succeed("networkctl status wg-relay")
        assert "unmanaged" in net_out.lower(), net_out

        assert security_score(vps, "tender-stack-relay-key.service") <= 0.5
        assert security_score(vps, "tender-stack-relay-wg.service") <= 1.5
        assert security_score(vps, "haproxy.service") <= 2.0
        assert security_score(origin, "tender-stack-relay-client-key.service") <= 0.5
        assert security_score(origin, "tender-stack-relay-client-wg.service") <= 1.5
        assert security_score(origin, "tender-stack-relay-client-check.service") <= 1.5

        vps.succeed("printf '%s\\n' '${vpsPriv}' > /var/lib/tender-stack-relay/wireguard.key && chmod 0600 /var/lib/tender-stack-relay/wireguard.key")
        origin.succeed("printf '%s\\n' '${originPriv}' > /var/lib/tender-stack-relay-client/wireguard.key && chmod 0600 /var/lib/tender-stack-relay-client/wireguard.key")
        vps.succeed("systemctl restart tender-stack-relay-wg.service")
        origin.succeed("systemctl restart tender-stack-relay-client-wg.service")
        peer2.succeed("systemctl restart tender-stack-relay-client-wg.service")
        assert vps.succeed("tender-stack-relay-pubkey").strip() == "${vpsPub}"
        assert origin.succeed("tender-stack-relay-client-pubkey").strip() == "${originPub}"
        assert peer2.succeed("tender-stack-relay-client-pubkey").strip() == "${peer2Pub}"

        origin.wait_until_succeeds(
            "test \"$(wg show wg-relay latest-handshakes | awk '{print $2}')\" -gt 0",
            timeout=30,
        )
        peer2.wait_until_succeeds(
            "test \"$(wg show wg-relay latest-handshakes | awk '{print $2}')\" -gt 0",
            timeout=30,
        )
        origin.wait_for_unit("nginx.service")

    with subtest("end-to-end TLS without relay MITM and direct vs relayed listener scoping"):
        origin.wait_until_succeeds("bitcoin-cli-regtest getblockchaininfo", timeout=60)
        origin.succeed("bitcoin-cli-regtest generatetodescriptor 1 'raw(51)'")
        origin.wait_until_succeeds("curl -sf http://127.0.0.1:3002/blocks/tip/height", timeout=60)

        origin.wait_for_unit("rgs-regtest.service")
        snap_small = "snapshot__calculated-at:1700000000__range:full-scope__previous-sync:0.lngossip"
        snap_big = "snapshot__calculated-at:1700000001__range:full-scope__previous-sync:1.lngossip"
        origin.succeed(
            "install -d -m 0750 -o rgs-regtest -g rgs-regtest "
            "/var/lib/rgs-regtest/snapshots /var/lib/rgs-regtest/snapshots/v2 "
            "/var/lib/rgs-regtest/symlinks /var/lib/rgs-regtest/symlinks/v2 "
            f"&& printf 'LDK-SNAPSHOT-RELAY' > /var/lib/rgs-regtest/snapshots/v2/{snap_small} "
            f"&& dd if=/dev/urandom of=/var/lib/rgs-regtest/snapshots/v2/{snap_big} bs=1048576 count=2 status=none "
            "&& date +%s > /var/lib/rgs-regtest/symlinks/update_time.txt "
            f"&& chown rgs-regtest:rgs-regtest /var/lib/rgs-regtest/snapshots/v2/{snap_small} /var/lib/rgs-regtest/snapshots/v2/{snap_big} /var/lib/rgs-regtest/symlinks/update_time.txt "
            f"&& chmod 0640 /var/lib/rgs-regtest/snapshots/v2/{snap_small} /var/lib/rgs-regtest/snapshots/v2/{snap_big} /var/lib/rgs-regtest/symlinks/update_time.txt "
            f"&& ln -sfn ../../snapshots/v2/{snap_small} /var/lib/rgs-regtest/symlinks/v2/0.bin "
            f"&& ln -sfn ../../snapshots/v2/{snap_big} /var/lib/rgs-regtest/symlinks/v2/1.bin "
            "&& chown -h rgs-regtest:rgs-regtest /var/lib/rgs-regtest/symlinks/v2/0.bin /var/lib/rgs-regtest/symlinks/v2/1.bin"
        )
        big_sha = origin.succeed(f"sha256sum /var/lib/rgs-regtest/snapshots/v2/{snap_big} | awk '{{print $1}}'").strip()

        haproxy_cfg = vps.succeed("cat /etc/haproxy.cfg")
        bind_server_lines = [
            line for line in haproxy_cfg.splitlines()
            if re.match(r"^\s*(bind|server)\s+", line)
        ]
        assert bind_server_lines, haproxy_cfg
        for line in bind_server_lines:
            assert not re.search(r"\b(ssl|crt)\b", line), line
        for absent in ["/etc/haproxy", "/var/lib/haproxy", "/var/lib/acme", "/etc/proxy-certs", "/run/secrets"]:
            vps.succeed(f"test ! -e {absent}")
        relay_state_files = vps.succeed("find -L /var/lib/tender-stack-relay -type f").splitlines()
        assert relay_state_files == ["/var/lib/tender-stack-relay/wireguard.key"], relay_state_files

        for svc in ["vss", "esplora", "rgs"]:
            origin_fp = origin.succeed(
                f"openssl x509 -in /etc/proxy-certs/{svc}.crt -noout -fingerprint -sha256"
            ).strip()
            relayed_fp = client.succeed(
                f"openssl s_client -connect 198.51.100.1:443 -servername {svc}.example.test </dev/null 2>/dev/null "
                "| openssl x509 -noout -fingerprint -sha256"
            ).strip()
            assert relayed_fp == origin_fp, (svc, origin_fp, relayed_fp)

        for route in ["getObject", "getLease", "acquireLease", "renewLease", "releaseLease"]:
            code = client.succeed(
                "curl -sk --interface 198.51.100.10 -o /dev/null -w '%{http_code}' "
                "--resolve vss.example.test:443:198.51.100.1 "
                f"-X POST https://vss.example.test/vss/{route}"
            ).strip()
            assert code == "401", (route, code)

        rgs_body = client.succeed(
            "curl -skf --interface 198.51.100.10 --resolve rgs.example.test:443:198.51.100.1 "
            "https://rgs.example.test/snapshot/v2/0"
        )
        assert rgs_body == "LDK-SNAPSHOT-RELAY", rgs_body

        for direct_ip in ["127.0.0.1", "203.0.113.1"]:
            code = origin.succeed(
                f"curl -sk -o /dev/null -w '%{{http_code}}' --resolve vss.example.test:443:{direct_ip} "
                "-X POST https://vss.example.test/vss/getObject"
            ).strip()
            assert code == "401", (direct_ip, code)
        rc_bare, out_bare = origin.execute(
            "curl -skS --resolve vss.example.test:443:10.100.0.2 -X POST https://vss.example.test/vss/getObject"
        )
        assert rc_bare in (35, 52, 56), (rc_bare, out_bare)

    with subtest("strict SNI rejection proven with origin nft SYN counter"):
        origin.succeed("nft add table inet test-sni-count")
        origin.succeed("nft 'add chain inet test-sni-count in { type filter hook input priority -20; policy accept; }'")
        origin.succeed("nft 'add rule inet test-sni-count in iifname \"wg-relay\" tcp dport 443 ct state new counter'")

        def syn_count():
            out = origin.succeed("nft list table inet test-sni-count")
            m = re.search(r"packets (\d+)", out)
            assert m, out
            return int(m.group(1))

        before = syn_count()
        rc_unknown, out_unknown = client.execute(
            "curl -skS --max-time 5 --interface 198.51.100.10 --resolve evil.example.test:443:198.51.100.1 https://evil.example.test/"
        )
        assert rc_unknown in (35, 52, 56), (rc_unknown, out_unknown)
        rc_bare_ip, out_bare_ip = client.execute(
            "curl -skS --max-time 5 --interface 198.51.100.10 https://198.51.100.1/"
        )
        assert rc_bare_ip in (35, 52, 56), (rc_bare_ip, out_bare_ip)
        rc_http443, out_http443 = client.execute(
            "curl -sS --max-time 5 --interface 198.51.100.10 http://198.51.100.1:443/"
        )
        assert rc_http443 in (52, 56), (rc_http443, out_http443)
        rc_http80, out_http80 = client.execute(
            "curl -sS --connect-timeout 2 --max-time 3 --interface 198.51.100.10 http://198.51.100.1:80/"
        )
        assert rc_http80 == 28, (rc_http80, out_http80)
        vps.fail("ss -tln | grep -q ':80 '")
        after_reject = syn_count()
        assert after_reject == before, f"rejected connections crossed the tunnel: before={before} after={after_reject}"

        valid_code = client.succeed(
            "curl -sk --interface 198.51.100.10 -o /dev/null -w '%{http_code}' "
            "--resolve vss.example.test:443:198.51.100.1 -X POST https://vss.example.test/vss/getObject"
        ).strip()
        assert valid_code == "401", valid_code
        after_valid = syn_count()
        assert after_valid == before + 1, f"origin SYN counter did not observe valid tunneled request: before={before} after={after_valid}"
        origin.succeed("nft delete table inet test-sni-count")

    with subtest("real client IP rate limiting over PROXY v2 (IPv4 /32, IPv6 /64, v6only) and HAProxy IPv6 /64 conn_cur cap"):
        c1 = client.succeed("curl -sk --interface 198.51.100.10 -o /dev/null -w '%{http_code}' --resolve esplora.example.test:443:198.51.100.1 https://esplora.example.test/blocks/tip/height").strip()
        c2 = client.succeed("curl -sk --interface 198.51.100.10 -o /dev/null -w '%{http_code}' --resolve esplora.example.test:443:198.51.100.1 https://esplora.example.test/blocks/tip/height").strip()
        c3 = client.succeed("curl -sk --interface 198.51.100.10 -o /dev/null -w '%{http_code}' --resolve esplora.example.test:443:198.51.100.1 https://esplora.example.test/scripthash/sentinel-relay-429").strip()
        c4 = client.succeed("curl -sk --interface 198.51.100.20 -o /dev/null -w '%{http_code}' --resolve esplora.example.test:443:198.51.100.1 https://esplora.example.test/blocks/tip/height").strip()
        assert (c1, c2, c3, c4) == ("200", "200", "429", "200"), (c1, c2, c3, c4)

        v1 = client.succeed("curl -sk --interface fd00:1::1 -o /dev/null -w '%{http_code}' --resolve esplora.example.test:443:[fd00:1::ff] https://esplora.example.test/blocks/tip/height").strip()
        v2 = client.succeed("curl -sk --interface fd00:1::2 -o /dev/null -w '%{http_code}' --resolve esplora.example.test:443:[fd00:1::ff] https://esplora.example.test/blocks/tip/height").strip()
        v3 = client.succeed("curl -sk --interface fd00:1::2 -o /dev/null -w '%{http_code}' --resolve esplora.example.test:443:[fd00:1::ff] https://esplora.example.test/blocks/tip/height").strip()
        v4 = client.succeed("curl -sk --interface fd00:2::1 -o /dev/null -w '%{http_code}' --resolve esplora.example.test:443:[fd00:2::ff] https://esplora.example.test/blocks/tip/height").strip()
        assert (v1, v2, v3, v4) == ("200", "200", "429", "200"), (v1, v2, v3, v4)

        cap_script = """
    import socket, ssl, time
    def open_tls(src, dst):
        raw = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
        raw.settimeout(5)
        raw.bind((src, 0))
        raw.connect((dst, 443))
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        return ctx.wrap_socket(raw, server_hostname="vss.example.test")

    def assert_vss_401(s):
        s.sendall(b"POST /vss/getObject HTTP/1.1\\r\\nHost: vss.example.test\\r\\nContent-Length: 0\\r\\n\\r\\n")
        resp = s.recv(128)
        assert b"401" in resp, resp

    held = [
        open_tls("fd00:1::1", "fd00:1::ff"),
        open_tls("fd00:1::1", "fd00:1::ff"),
        open_tls("fd00:1::2", "fd00:1::ff"),
        open_tls("fd00:1::2", "fd00:1::ff"),
    ]
    rejected = False
    try:
        extra = open_tls("fd00:1::2", "fd00:1::ff")
        extra.close()
    except (ssl.SSLError, ConnectionResetError, ConnectionRefusedError, BrokenPipeError):
        rejected = True
    other = open_tls("fd00:2::1", "fd00:2::ff")
    assert_vss_401(other)
    other.close()
    for s in held:
        assert_vss_401(s)
    held.pop().close()
    time.sleep(0.2)
    reopened = open_tls("fd00:1::2", "fd00:1::ff")
    assert_vss_401(reopened)
    reopened.close()
    for s in held:
        s.close()
    assert rejected, "5th concurrent IPv6 connection in same /64 was not rejected"
    """
        client.succeed(f"python3 -c {shlex.quote(cap_script)}")

    with subtest("constrained outer MTU 1420 transfers 2 MiB body cleanly"):
        assert json.loads(vps.succeed("ip -j link show dev eth2"))[0]["mtu"] == 1420
        assert json.loads(origin.succeed("ip -j link show dev eth1"))[0]["mtu"] == 1420
        dl_sha = client.succeed(
            "curl -skf --max-time 30 --interface 198.51.100.10 --resolve rgs.example.test:443:198.51.100.1 "
            "https://rgs.example.test/snapshot/v2/1 | sha256sum | awk '{print $1}'"
        ).strip()
        assert dl_sha == big_sha, (dl_sha, big_sha)

    with subtest("bidirectional nftables isolation and real off-tunnel PROXY-drop proof"):
        assert not tcp_probe(origin, "10.100.0.1", 22, src="10.100.0.2")
        assert not tcp_probe(origin, "10.100.0.1", 443, src="10.100.0.2")
        assert tcp_probe(vps, "10.100.0.3", 443, src="10.100.0.1")
        vps.succeed("nft add table inet test-cross-peer")
        vps.succeed("nft 'add chain inet test-cross-peer fwd_pre { type filter hook forward priority -20; policy accept; }'")
        vps.succeed("nft 'add rule inet test-cross-peer fwd_pre iifname \"wg-relay\" oifname \"wg-relay\" ip saddr 10.100.0.2 ip daddr 10.100.0.3 tcp dport 443 counter'")
        vps.succeed("nft 'add chain inet test-cross-peer post { type filter hook postrouting priority 0; policy accept; }'")
        vps.succeed("nft 'add rule inet test-cross-peer post oifname \"wg-relay\" ip saddr 10.100.0.2 ip daddr 10.100.0.3 tcp dport 443 counter'")
        origin.succeed("wg set wg-relay peer '${vpsPub}' allowed-ips 10.100.0.1/32,10.100.0.3/32 && ip route add 10.100.0.3/32 dev wg-relay")
        try:
            assert not tcp_probe(origin, "10.100.0.3", 443, src="10.100.0.2")
            fwd_out = vps.succeed("nft list chain inet test-cross-peer fwd_pre")
            post_out = vps.succeed("nft list chain inet test-cross-peer post")
            m_fwd = re.search(r"packets (\d+)", fwd_out)
            m_post = re.search(r"packets (\d+)", post_out)
            assert m_fwd and int(m_fwd.group(1)) >= 1, fwd_out
            assert m_post and int(m_post.group(1)) == 0, post_out
        finally:
            origin.succeed("ip route del 10.100.0.3/32 dev wg-relay && wg set wg-relay peer '${vpsPub}' allowed-ips 10.100.0.1/32")
            vps.succeed("nft delete table inet test-cross-peer")

        assert tcp_probe(origin, "203.0.113.10", 8080, src="203.0.113.1")
        assert not tcp_probe(vps, "10.100.0.2", 22, src="10.100.0.1")
        vps.succeed("wg set wg-relay peer '${originPub}' allowed-ips 10.100.0.2/32,203.0.113.0/24 && ip route add 203.0.113.0/24 dev wg-relay")
        try:
            assert not tcp_probe(vps, "203.0.113.1", 443, src="10.100.0.1")
            assert not tcp_probe(vps, "203.0.113.10", 8080, src="10.100.0.1")
        finally:
            vps.succeed("ip route del 203.0.113.0/24 dev wg-relay && wg set wg-relay peer '${originPub}' allowed-ips 10.100.0.2/32")

        def output_drop_packets():
            out = vps.succeed("nft list chain inet tender-stack-relay output")
            m = re.search(r"counter packets (\d+) bytes \d+ drop", out)
            assert m, out
            return int(m.group(1))

        drops_before = output_drop_packets()
        vps.succeed("systemctl stop tender-stack-relay-wg.service")
        vps.succeed("ip link add dummy0 type dummy && ip addr add 10.100.0.1/32 dev dummy0 && ip link set dummy0 up && ip route add 10.100.0.2/32 dev eth2")
        vps.succeed("tcpdump -i eth2 -n -c 1 'host 10.100.0.2' -w /tmp/leak.pcap >/dev/null 2>&1 & echo $! > /tmp/tcpdump.pid")
        time.sleep(1)
        rc_down, _ = client.execute(
            "curl -skS --max-time 6 --interface 198.51.100.10 --resolve vss.example.test:443:198.51.100.1 "
            "-X POST https://vss.example.test/vss/getObject"
        )
        assert rc_down != 0
        vps.succeed("kill -INT $(cat /tmp/tcpdump.pid) 2>/dev/null || true; sleep 0.5")
        pcap_lines = vps.succeed("tcpdump -nn -r /tmp/leak.pcap 2>/dev/null | wc -l").strip()
        assert int(pcap_lines) == 0, f"off-tunnel packets leaked on eth2: {pcap_lines}"
        drops_after = output_drop_packets()
        assert drops_after > drops_before, (drops_before, drops_after)
        vps.succeed("rm -f /tmp/leak.pcap /tmp/tcpdump.pid && ip route del 10.100.0.2/32 dev eth2 && ip link del dummy0")
        vps.succeed("systemctl start tender-stack-relay-wg.service")
        origin.succeed("systemctl restart tender-stack-relay-client-wg.service")
        origin.wait_until_succeeds(
            "test \"$(wg show wg-relay latest-handshakes | awk '{print $2}')\" -gt 0",
            timeout=30,
        )

    with subtest("zero client-IP logging on VPS relay plane, Esplora privacy on origin, and HAProxy reload"):
        vps.succeed("journalctl --sync")
        vps_haproxy_logs = vps.succeed("journalctl -u haproxy.service --no-pager")
        assert "haproxy" in vps_haproxy_logs.lower(), vps_haproxy_logs
        vps_logs = vps_haproxy_logs + vps.succeed("journalctl -k --no-pager")
        for ip_addr in ["198.51.100.10", "198.51.100.20", "fd00:1::1", "fd00:1::2", "fd00:2::1"]:
            assert ip_addr not in vps_logs, f"client IP {ip_addr} leaked in VPS logs"
            rc_varlog, out_varlog = vps.execute(f"grep -rnF {shlex.quote(ip_addr)} /var/log")
            assert rc_varlog == 1, (ip_addr, rc_varlog, out_varlog)

        origin.succeed("journalctl --sync")
        access_log = origin.succeed("cat /var/log/nginx/access.log")
        assert "POST /vss/getObject" in access_log, access_log
        assert "198.51.100.10 " in access_log, access_log
        origin_logs = origin.succeed("journalctl -u nginx.service --no-pager")
        origin_logs += origin.succeed("find /var/log/nginx -type f -exec cat {} +")
        assert "sentinel-relay-429" not in origin_logs, "Esplora path leaked in origin nginx logs"

        vps.succeed("systemctl reload haproxy.service")
        vps_status = status_report(vps, 0)
        assert vps_status["healthy"] is True, vps_status
        code = client.succeed(
            "curl -sk --interface 198.51.100.10 -o /dev/null -w '%{http_code}' "
            "--resolve vss.example.test:443:198.51.100.1 -X POST https://vss.example.test/vss/getObject"
        ).strip()
        assert code == "401", code

    with subtest("production-threshold handshake-age check (maxHandshakeAge = 300s) and status integration"):
        def latest_hs():
            return int(origin.succeed("wg show wg-relay latest-handshakes | awk '{print $2}'").strip())

        ts0 = latest_hs()
        assert ts0 > 0, ts0
        origin.succeed("systemctl start tender-stack-relay-client-check.service")
        ok0 = status_report(origin, 0)
        assert ok0["healthy"] is True, ok0
        chk0 = next(c for c in ok0["checks"] if c["unit"] == "tender-stack-relay-client-check.service")
        assert chk0["healthy"] is True and chk0["timer"] == "tender-stack-relay-client-check.timer", chk0

        # WireGuard REKEY_AFTER_TIME is 120s and REJECT_AFTER_TIME is 180s (kernel wireguard/messages.h).
        time.sleep(210)
        ts1 = latest_hs()
        assert ts1 > ts0, f"WireGuard did not rekey during 210s idle window: ts0={ts0} ts1={ts1}"
        origin.succeed("systemctl start tender-stack-relay-client-check.service")
        ok1 = status_report(origin, 0)
        assert ok1["healthy"] is True, ok1

        vps.succeed("nft add table inet test-block-wg")
        vps.succeed("nft 'add chain inet test-block-wg in { type filter hook input priority -20; policy accept; }'")
        vps.succeed("nft 'add rule inet test-block-wg in iifname \"eth2\" udp dport 51820 drop'")

        stale_deadline = time.monotonic() + 360
        while True:
            now = int(origin.succeed("date +%s").strip())
            hs = latest_hs()
            if now - hs > 305:
                break
            assert time.monotonic() < stale_deadline, f"handshake did not become stale: now={now} hs={hs}"
            time.sleep(10)

        cursor = origin.succeed("journalctl -n0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        rc_stale, _ = origin.execute("systemctl start tender-stack-relay-client-check.service")
        assert rc_stale != 0, rc_stale
        origin.succeed("journalctl --sync")
        stale_log = origin.succeed(f"journalctl -u tender-stack-relay-client-check.service --after-cursor='{cursor}' --no-pager")
        assert "latest handshake is" in stale_log and "max 300s" in stale_log, stale_log

        bad = status_report(origin, 1)
        assert bad["healthy"] is False, bad
        chk_bad = next(c for c in bad["checks"] if c["unit"] == "tender-stack-relay-client-check.service")
        assert chk_bad["healthy"] is False and chk_bad["reason"] == "failed", chk_bad

        vps.succeed("nft delete table inet test-block-wg")
        origin.wait_until_succeeds(
            f"test \"$(wg show wg-relay latest-handshakes | awk '{{print $2}}')\" -gt {ts1}",
            timeout=90,
        )
        origin.succeed("systemctl start tender-stack-relay-client-check.service")
        recovered = status_report(origin, 0)
        assert recovered["healthy"] is True, recovered
  '';
}
