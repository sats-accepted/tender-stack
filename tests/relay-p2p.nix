# Spec: specs/architecture.md: multi-VM Lightning P2P ingress relay test covering decoupled ldk-server startup, DNS endpoint resolution unit, BOLT #8 channel open and payment through raw TCP forward, IPv4 /32 and layered IPv6 /48 connection caps, bidirectional nftables isolation, and systemd hardening.
{ module }:
let
  # Trivial zero-entropy test-only Curve25519 keys for deterministic multi-VM pairing.
  vpsPriv = "CAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEA=";
  vpsPub = "QiyOemIn17yhNQs+K7cnn3iXuHu2hUt4PGDoAxGuMHk=";
  originPriv = "EAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEA=";
  originPub = "jSD4x7v7mvPaTvUy7UTvxozmQrxdDFyx17kblsdO3wI=";

  rpcPass = "test-only-regtest-rpc";
  rpcCalls = [
    "estimatesmartfee"
    "getbestblockhash"
    "getblock"
    "getblockchaininfo"
    "getblockcount"
    "getblockhash"
    "getblockheader"
    "getmempoolentry"
    "getmempoolinfo"
    "getnetworkinfo"
    "getrawmempool"
    "getrawtransaction"
    "gettxout"
    "sendrawtransaction"
    "submitpackage"
    "testmempoolaccept"
    "createwallet"
    "getbalance"
    "getbalances"
    "getnewaddress"
    "gettransaction"
    "getwalletinfo"
    "listunspent"
    "listwallets"
    "loadwallet"
    "sendmany"
    "sendtoaddress"
    "generatetoaddress"
  ];
in
{
  name = "relay-p2p";

  nodes = {
    vps =
      { lib, pkgs, ... }:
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
                  address = "fd00:48:0:1::ff";
                  prefixLength = 64;
                }
                {
                  address = "fd00:48:0:2::ff";
                  prefixLength = 64;
                }
                {
                  address = "fd00:48:0:3::ff";
                  prefixLength = 64;
                }
              ];
            };
            eth2.ipv4.addresses = [
              {
                address = "192.0.2.1";
                prefixLength = 24;
              }
            ];
          };
        };

        systemd.services.vps-wg-key = {
          before = [ "tender-stack-relay-wg.service" ];
          requiredBy = [ "tender-stack-relay-wg.service" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            install -d -m 0700 /run/secrets
            printf '%s\n' ${lib.escapeShellArg vpsPriv} > /run/secrets/vps-wg.key
            chmod 0600 /run/secrets/vps-wg.key
          '';
        };

        services = {
          openssh.enable = true;
          tender-stack.relay = {
            enable = true;
            enableIPv6 = true;
            tunnel.privateKeyFile = "/run/secrets/vps-wg.key";
            firewall.interfaces = [
              "eth1"
              "eth2"
            ];
            tunnels.origin = {
              publicKey = originPub;
              address = "10.100.0.2";
              tcpForwards = [
                {
                  listenPort = 19735;
                  targetPort = 19735;
                  maxConns = 32;
                  maxConnsPerIp = 2;
                  connRatePer10s = 20;
                }
                {
                  listenPort = 19736;
                  targetPort = 19735;
                  enableIPv6 = true;
                  maxConns = 32;
                  maxConnsPerIp = 2;
                  connRatePer10s = 20;
                  maxConnsPerIPv6Prefix48 = 3;
                  ipv6MaxConns = 16;
                }
              ];
            };
          };
        };

        environment.systemPackages = [ pkgs.python3 ];
      };

    origin =
      { lib, pkgs, ... }:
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
          hosts."192.0.2.1" = [ "relay.example.test" ];
          interfaces = {
            eth1.ipv4.addresses = [
              {
                address = "192.0.2.2";
                prefixLength = 24;
              }
            ];
            eth2.ipv4.addresses = [
              {
                address = "203.0.113.1";
                prefixLength = 24;
              }
            ];
          };
          firewall.interfaces.eth2.allowedTCPPorts = [ 18443 ];
        };

        systemd.services.origin-wg-key = {
          before = [ "tender-stack-relay-client-wg.service" ];
          requiredBy = [ "tender-stack-relay-client-wg.service" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            install -d -m 0700 /run/secrets
            printf '%s\n' ${lib.escapeShellArg originPriv} > /run/secrets/origin-wg.key
            chmod 0600 /run/secrets/origin-wg.key
          '';
        };

        services = {
          openssh.enable = true;
          bitcoind.regtest.extraCmdlineOptions = [ "-fallbackfee=0.0001" ];
          tender-stack = {
            bitcoind.regtest = {
              enable = true;
              package = pkgs.bitcoind;
              wallet = true;
              rpc = {
                bind = [ "203.0.113.1" ];
                allowFrom = [ "203.0.113.2" ];
                users.payer = {
                  passwordFile = "/etc/regtest-rpc-password";
                  calls = rpcCalls;
                };
              };
            };
            ldk-server.regtest = {
              enable = true;
              alias = "relay-lsp";
              bindAddress = "0.0.0.0";
              firewall.interfaces = [ "wg-relay" ];
            };
            relay-client = {
              enable = true;
              endpoint = "relay.example.test:51820";
              serverPublicKey = vpsPub;
              serverAddress = "10.100.0.1";
              address = "10.100.0.2";
              allowedTCPPorts = [ 19735 ];
              privateKeyFile = "/run/secrets/origin-wg.key";
            };
          };
        };

        environment = {
          etc."regtest-rpc-password".text = rpcPass;
          systemPackages = [
            pkgs.jq
            pkgs.python3
          ];
        };
      };

    payer =
      {
        lib,
        nodes,
        pkgs,
        ...
      }:
      let
        ldkPkg = nodes.origin.services.tender-stack.ldk-server.regtest.package;
        lsps2Section =
          if ldkPkg.tender-stack.lsps2Service or false then
            ''
              [liquidity.lsps2_service]
              advertise_service = false
              channel_opening_fee_ppm = 0
              channel_over_provisioning_ppm = 0
              min_channel_opening_fee_msat = 0
              min_channel_lifetime = 0
              max_client_to_self_delay = 0
              min_payment_size_msat = 0
              max_payment_size_msat = 0
              client_trusts_lsp = false
              disable_client_reserve = false
            ''
            + lib.optionalString (ldkPkg.tender-stack.lsps2Splice or false) ''
              existing_client_buys = "open"
            ''
          else
            "";
        payerConfig = pkgs.writeText "payer-ldk.toml" ''
          [node]
          network = "regtest"
          listening_addresses = ["127.0.0.1:29735"]
          grpc_service_address = "127.0.0.1:23536"
          alias = "relay-payer"
          announcement_addresses = []
          enable_zero_fee_commitments = true
          anchor_per_channel_reserve_sats = 0
          [storage.disk]
          dir_path = "/var/lib/payer-ldk"
          [log]
          level = "Info"
          log_to_file = false
          [bitcoind]
          rpc_address = "203.0.113.1:18443"
          rpc_user = "payer"
          rpc_password = "${rpcPass}"
          ${lsps2Section}
        '';
      in
      {
        virtualisation = {
          vlans = [
            1
            3
          ];
          memorySize = 1536;
          diskSize = 2048;
        };

        networking = {
          useDHCP = false;
          interfaces = {
            eth1 = {
              ipv4.addresses = [
                {
                  address = "198.51.100.10";
                  prefixLength = 24;
                }
              ];
              ipv6.addresses = [
                {
                  address = "fd00:48:0:1::1";
                  prefixLength = 64;
                }
                {
                  address = "fd00:48:0:2::1";
                  prefixLength = 64;
                }
                {
                  address = "fd00:48:0:3::1";
                  prefixLength = 64;
                }
              ];
            };
            eth2.ipv4.addresses = [
              {
                address = "203.0.113.2";
                prefixLength = 24;
              }
            ];
          };
        };

        systemd.services.payer-ldk = {
          wantedBy = [ "multi-user.target" ];
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          serviceConfig = {
            Type = "notify";
            ExecStart = "${lib.getExe ldkPkg} /etc/payer-ldk.toml";
            StateDirectory = "payer-ldk";
            Restart = "on-failure";
            RestartSec = 2;
          };
        };

        environment = {
          etc."payer-ldk.toml".source = payerConfig;
          systemPackages = [
            ldkPkg
            pkgs.bitcoind
            pkgs.jq
            pkgs.python3
          ];
        };
      };

    overlap =
      { ... }:
      {
        imports = [ module ];

        virtualisation = {
          vlans = [
            1
            2
          ];
          memorySize = 384;
          diskSize = 1024;
        };

        networking = {
          useDHCP = false;
          defaultGateway = {
            address = "198.51.100.1";
            interface = "eth1";
          };
          interfaces = {
            eth1.ipv4.addresses = [
              {
                address = "198.51.100.50";
                prefixLength = 24;
              }
            ];
            eth2.ipv4.addresses = [
              {
                address = "10.100.0.50";
                prefixLength = 24;
              }
            ];
          };
        };

        services.tender-stack.relay-client = {
          enable = true;
          endpoint = "192.0.2.1:51820";
          serverPublicKey = vpsPub;
          serverAddress = "10.100.0.1";
          address = "10.100.0.2";
          allowedTCPPorts = [ 19735 ];
        };
      };
  };

  testScript = ''
    import json
    import re
    import shlex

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

    start_all()
    vps.wait_for_unit("tender-stack-relay-wg.service")
    vps.wait_for_unit("haproxy.service")
    vps.wait_for_unit("sshd.service")
    vps.wait_for_open_port(19735)
    vps.wait_for_open_port(19736)

    origin.wait_for_unit("tender-stack-relay-client-wg.service")
    origin.wait_for_unit("tender-stack-relay-client-endpoint.service")
    origin.wait_for_unit("bitcoind-regtest.service")
    origin.wait_for_unit("ldk-server-regtest.service")
    origin.wait_for_unit("sshd.service")
    origin.wait_until_succeeds(
        "test \"$(wg show wg-relay latest-handshakes | awk '{print $2}')\" -gt 0",
        timeout=45,
    )

    with subtest("DNS endpoint unit hardening and decoupled ldk-server startup without wg-relay"):
        assert security_score(vps, "tender-stack-relay-wg.service") <= 1.5
        assert security_score(vps, "haproxy.service") <= 2.0
        assert security_score(origin, "tender-stack-relay-client-wg.service") <= 1.5
        assert security_score(origin, "tender-stack-relay-client-endpoint.service") <= 1.6
        assert security_score(origin, "tender-stack-relay-client-check.service") <= 1.5

        origin.succeed("systemctl stop tender-stack-relay-client-wg.service")
        origin.fail("ip link show dev wg-relay")
        origin.succeed("systemctl restart ldk-server-regtest.service")
        origin.wait_for_unit("ldk-server-regtest.service")
        origin.succeed("systemctl start tender-stack-relay-client-wg.service")
        origin.wait_for_unit("tender-stack-relay-client-endpoint.service")
        origin.wait_until_succeeds(
            "test \"$(wg show wg-relay latest-handshakes | awk '{print $2}')\" -gt 0",
            timeout=45,
        )

    with subtest("bidirectional nftables isolation and direct P2P refusal"):
        assert tcp_probe(vps, "10.100.0.2", 19735, src="10.100.0.1")
        assert not tcp_probe(origin, "10.100.0.1", 22, src="10.100.0.2")
        assert not tcp_probe(origin, "10.100.0.1", 19735, src="10.100.0.2")
        assert not tcp_probe(vps, "10.100.0.2", 22, src="10.100.0.1")
        assert not tcp_probe(payer, "203.0.113.1", 19735, src="203.0.113.2")

    with subtest("BOLT #8 E2E channel open and Lightning payment through VPS raw TCP forward"):
        bc = "bitcoin-cli -regtest -rpcconnect=203.0.113.1 -rpcport=18443 -rpcuser=payer -rpcpassword=${rpcPass}"
        payer.wait_until_succeeds(f"{bc} getblockchaininfo", timeout=60)
        payer.succeed(f"{bc} createwallet payer")
        payer.succeed(f"{bc} -rpcwallet=payer generatetoaddress 101 $({bc} -rpcwallet=payer getnewaddress)")

        payer.wait_for_unit("payer-ldk.service")
        payer_cli = "ldk-server-cli -c /etc/payer-ldk.toml"
        origin_cli = "ldk-server-cli-regtest"

        payer_addr = json.loads(payer.succeed(f"{payer_cli} onchain-receive"))["address"]
        payer.succeed(f"{bc} -rpcwallet=payer sendtoaddress {payer_addr} 0.1")
        payer.succeed(f"{bc} -rpcwallet=payer generatetoaddress 6 $({bc} -rpcwallet=payer getnewaddress)")
        payer.wait_until_succeeds(
            f"{payer_cli} get-balances | grep -q '\"spendable_onchain_balance_sats\": [1-9]'",
            timeout=120,
        )

        lsp_id = json.loads(origin.succeed(f"{origin_cli} get-node-info"))["node_id"]
        payer.succeed(f"{payer_cli} open-channel {lsp_id} 198.51.100.1:19735 500000sat")
        payer.wait_until_succeeds(f"[ $({bc} getmempoolinfo | jq .size) -ge 1 ]", timeout=60)
        payer.succeed(f"{bc} -rpcwallet=payer generatetoaddress 6 $({bc} -rpcwallet=payer getnewaddress)")
        payer.wait_until_succeeds(
            f"{payer_cli} list-channels | grep -q '\"is_usable\": true'",
            timeout=120,
        )
        origin.wait_until_succeeds(
            f"{origin_cli} list-channels | grep -q '\"is_usable\": true'",
            timeout=120,
        )

        invoice = json.loads(origin.succeed(f"{origin_cli} bolt11-receive -d relay-test 50000000msat"))["invoice"]
        payment_id = json.loads(payer.succeed(f"{payer_cli} bolt11-send {invoice}"))["payment_id"]
        payer.wait_until_succeeds(
            f"{payer_cli} list-payments | jq -e '.list[] | select(.payment_id == \"{payment_id}\" and .status == \"SUCCEEDED\")'",
            timeout=120,
        )
        origin.wait_until_succeeds(
            f"{origin_cli} list-payments | jq -e '.list[] | select(.status == \"SUCCEEDED\" and .amount_msat == 50000000)'",
            timeout=60,
        )
        origin_chans = json.loads(origin.succeed(f"{origin_cli} list-channels"))["channels"]
        assert any(c["outbound_capacity_msat"] > 0 for c in origin_chans), origin_chans

        payer.succeed("systemctl stop payer-ldk.service")

    with subtest("VPS P2P per-/32 IPv4 cap (2) and layered IPv6 /48 cap (3 across three /64s)"):
        assert not tcp_probe(payer, "fd00:48:0:1::ff", 19735, src="fd00:48:0:1::1")

        cap_v4 = """
    import select, socket, time
    def connect_v4():
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.settimeout(3)
        s.bind(("198.51.100.10", 0))
        s.connect(("198.51.100.1", 19735))
        return s

    held = [connect_v4(), connect_v4()]
    time.sleep(0.3)
    rejected = False
    try:
        s3 = connect_v4()
        # HAProxy tcp-request connection reject closes immediately on accept; TimeoutError means it stayed open.
        s3.settimeout(2)
        try:
            data = s3.recv(16)
            if data == b"":
                rejected = True
        finally:
            s3.close()
    except (ConnectionResetError, ConnectionRefusedError, BrokenPipeError):
        rejected = True
    assert select.select(held, [], [], 0.05)[0] == [], "held IPv4 P2P sockets closed unexpectedly"
    held.pop().close()
    time.sleep(0.2)
    reopened = connect_v4()
    assert select.select([reopened], [], [], 0.2)[0] == [], "replacement IPv4 P2P socket was rejected after slot freed"
    reopened.close()
    for s in held:
        s.close()
    assert rejected, "3rd concurrent IPv4 P2P connection was not rejected by maxConnsPerIp = 2"
    """
        payer.succeed(f"python3 -c {shlex.quote(cap_v4)}")

        cap_v6_p48 = """
    import select, socket, time
    def connect_v6(src, dst):
        s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
        s.settimeout(3)
        s.bind((src, 0))
        s.connect((dst, 19736))
        return s

    held = [
        connect_v6("fd00:48:0:1::1", "fd00:48:0:1::ff"),
        connect_v6("fd00:48:0:2::1", "fd00:48:0:2::ff"),
        connect_v6("fd00:48:0:3::1", "fd00:48:0:3::ff"),
    ]
    time.sleep(0.3)
    rejected = False
    try:
        s4 = connect_v6("fd00:48:0:1::1", "fd00:48:0:1::ff")
        # HAProxy tcp-request connection reject closes immediately on accept; TimeoutError means it stayed open.
        s4.settimeout(2)
        try:
            data = s4.recv(16)
            if data == b"":
                rejected = True
        finally:
            s4.close()
    except (ConnectionResetError, ConnectionRefusedError, BrokenPipeError):
        rejected = True
    assert select.select(held, [], [], 0.05)[0] == [], "held IPv6 P2P sockets closed unexpectedly"
    held.pop().close()
    time.sleep(0.2)
    reopened = connect_v6("fd00:48:0:1::1", "fd00:48:0:1::ff")
    assert select.select([reopened], [], [], 0.2)[0] == [], "replacement IPv6 P2P socket was rejected after slot freed"
    reopened.close()
    for s in held:
        s.close()
    assert rejected, "4th concurrent IPv6 connection across same /48 was not rejected by maxConnsPerIPv6Prefix48 = 3"
    """
        payer.succeed(f"python3 -c {shlex.quote(cap_v6_p48)}")

    with subtest("pre-flight route-overlap guard refuses LAN subnet overlap at boot and runtime"):
        def last_unit_log(node, unit):
            inv = node.succeed(f"systemctl show -P InvocationID {unit}").strip()
            return node.succeed(f"journalctl _SYSTEMD_INVOCATION_ID={inv} --no-pager -o cat")

        overlap.wait_for_unit("network-online.target")
        overlap.wait_for_unit("network-addresses-eth2.service")
        overlap.wait_until_succeeds(
            "test \"$(systemctl show -P ActiveState tender-stack-relay-client-wg.service)\" = failed",
            timeout=30,
        )
        overlap.fail("ip link show dev wg-relay")
        boot_gw = overlap.succeed("ip -4 route show default")
        assert "default via 198.51.100.1 dev eth1" in boot_gw, boot_gw
        boot_err = last_unit_log(overlap, "tender-stack-relay-client-wg.service")
        print(f"BOOT_OVERLAP_ERR: {boot_err}")
        assert "refusing to create wg-relay: tunnel address 10.100.0.2 overlaps existing on-link route 10.100.0.0/24 on eth2." in boot_err, boot_err
        assert "refusing to create wg-relay: peer address 10.100.0.1 overlaps existing on-link route 10.100.0.0/24 on eth2." in boot_err, boot_err
        assert "proxy.bindAddresses and proxyProtocol.bindAddresses if used" in boot_err, boot_err
        assert "serverAddress on every other origin of that relay" in boot_err, boot_err
        assert "rebuild the relay and every affected origin." in boot_err, boot_err
        assert "Note: removing a live LAN/VPC route can cut off this host; only if that route is stale" in boot_err, boot_err

        vps.succeed("ip route add default via 192.0.2.2 dev eth2")
        vps.succeed("systemctl restart tender-stack-relay-wg.service")
        vps.succeed("ip link show dev wg-relay")

        vps.succeed("ip link add ptp0 type dummy && ip link set ptp0 up && ip route replace default dev ptp0")
        vps.succeed("systemctl restart tender-stack-relay-wg.service")
        vps.succeed("ip link show dev wg-relay")
        vps.succeed("ip route replace default via 192.0.2.2 dev eth2 && ip link del ptp0")

        origin.succeed("ip route add default via 192.0.2.1 dev eth1")
        origin.succeed("systemctl restart tender-stack-relay-client-wg.service")
        origin.succeed("ip link show dev wg-relay")

        vps.succeed("systemctl stop tender-stack-relay-wg.service")
        vps.fail("ip link show dev wg-relay")
        vps.succeed("ip link add lan0 type dummy && ip addr add 10.100.0.50/24 dev lan0 && ip link set lan0 up")
        vps.fail("systemctl start tender-stack-relay-wg.service")
        vps.fail("ip link show dev wg-relay")
        vps_subnet_err = last_unit_log(vps, "tender-stack-relay-wg.service")
        print(f"RELAY_SUBNET_ERR: {vps_subnet_err}")
        assert "refusing to create wg-relay: tunnel address 10.100.0.1 overlaps existing on-link route 10.100.0.0/24 on lan0." in vps_subnet_err, vps_subnet_err
        assert "refusing to create wg-relay: tunnel origin peer address 10.100.0.2 overlaps existing on-link route 10.100.0.0/24 on lan0" in vps_subnet_err, vps_subnet_err
        assert "relay nftables output drop rules block off-tunnel traffic to 10.100.0.2 until rebuilt" in vps_subnet_err, vps_subnet_err
        assert "services.tender-stack.relay.tunnel.address" in vps_subnet_err, vps_subnet_err
        assert "services.tender-stack.relay.tunnels.origin.address" in vps_subnet_err, vps_subnet_err
        assert "proxy.bindAddresses and proxyProtocol.bindAddresses if used" in vps_subnet_err, vps_subnet_err

        vps.succeed("ip addr del 10.100.0.50/24 dev lan0 && ip addr add 10.100.0.2/32 dev lan0")
        vps.fail("systemctl start tender-stack-relay-wg.service")
        vps.fail("ip link show dev wg-relay")
        vps_local_err = last_unit_log(vps, "tender-stack-relay-wg.service")
        print(f"RELAY_LOCAL_ERR: {vps_local_err}")
        assert "refusing to create wg-relay: tunnel origin peer address 10.100.0.2 is already assigned locally on lan0" in vps_local_err, vps_local_err
        assert "Inspect: ip -4 addr show to 10.100.0.2" in vps_local_err, vps_local_err
        assert "services.tender-stack.relay.tunnels.origin.address" in vps_local_err, vps_local_err

        vps.succeed("ip link del lan0")
        vps.succeed("systemctl reset-failed tender-stack-relay-wg.service")
        vps.succeed("systemctl start tender-stack-relay-wg.service")
        vps.succeed("ip link show dev wg-relay")

        origin.succeed("systemctl stop tender-stack-relay-client-wg.service")
        origin.fail("ip link show dev wg-relay")
        origin.succeed("ip link add lan0 type dummy && ip addr add 10.100.0.50/24 dev lan0 && ip link set lan0 up")
        origin.fail("systemctl start tender-stack-relay-client-wg.service")
        origin.fail("ip link show dev wg-relay")
        client_subnet_err = last_unit_log(origin, "tender-stack-relay-client-wg.service")
        print(f"CLIENT_SUBNET_ERR: {client_subnet_err}")
        assert "refusing to create wg-relay: tunnel address 10.100.0.2 overlaps existing on-link route 10.100.0.0/24 on lan0." in client_subnet_err, client_subnet_err
        assert "refusing to create wg-relay: peer address 10.100.0.1 overlaps existing on-link route 10.100.0.0/24 on lan0." in client_subnet_err, client_subnet_err
        assert "services.tender-stack.relay-client.address" in client_subnet_err, client_subnet_err
        assert "services.tender-stack.relay-client.serverAddress" in client_subnet_err, client_subnet_err

        origin.succeed("ip addr del 10.100.0.50/24 dev lan0 && ip route add 10.100.0.1/32 dev lan0")
        origin.fail("systemctl start tender-stack-relay-client-wg.service")
        origin.fail("ip link show dev wg-relay")
        client_peer_err = last_unit_log(origin, "tender-stack-relay-client-wg.service")
        print(f"CLIENT_PEER_ERR: {client_peer_err}")
        assert "refusing to create wg-relay: peer address 10.100.0.1 overlaps existing on-link route 10.100.0.1 on lan0." in client_peer_err, client_peer_err
        assert "services.tender-stack.relay-client.serverAddress" in client_peer_err, client_peer_err

        origin.succeed("ip link del lan0")
        origin.succeed("systemctl reset-failed tender-stack-relay-client-wg.service")
        origin.succeed("systemctl start tender-stack-relay-client-wg.service")
        origin.wait_until_succeeds(
            "test \"$(wg show wg-relay latest-handshakes | awk '{print $2}')\" -gt 0",
            timeout=45,
        )
  '';
}
