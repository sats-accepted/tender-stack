# Spec: specs/architecture.md: pure unit tests for nix/address.nix.
{ pkgs }:
let
  inherit (pkgs) lib;
  address = import ../nix/address.nix lib;

  nodeId = "02${lib.fixedWidthString 64 "a" ""}";

  wrong = lib.runTests {
    testSocketAddress = {
      expr = map address.isSocketAddress [
        "203.0.113.10:9735"
        "[2001:db8::1]:9735"
        "node.example.test:9735"
        "${lib.fixedWidthString 56 "a" ""}.onion:9735"
        "203.0.113.10"
        "203.0.113.10:0"
        "203.0.113.10:65536"
        "[fe80::1]:9735"
        "999.0.0.1:9735"
        "short.onion:9735"
      ];
      expected = lib.replicate 4 true ++ lib.replicate 6 false;
    };
    testPeerUri = {
      expr = map address.peerUriType.check [
        "${nodeId}@203.0.113.10:9735"
        "${nodeId}@node.example.test:9735"
        nodeId
        "${nodeId}@203.0.113.10"
        "${nodeId}a@203.0.113.10:9735"
        "${lib.toUpper nodeId}@203.0.113.10:9735"
        "04${lib.fixedWidthString 64 "a" ""}@203.0.113.10:9735"
        [ "${nodeId}@203.0.113.10:9735" ]
      ];
      expected = lib.replicate 2 true ++ lib.replicate 6 false;
    };
    testIPv4Valid = {
      expr = map address.isIPv4 [
        "127.0.0.1"
        "127.0.0.2"
        "0.0.0.0"
        "192.0.2.1"
        "255.255.255.255"
      ];
      expected = lib.replicate 5 true;
    };
    testIPv4Invalid = {
      expr = map address.isIPv4 [
        "999.0.0.1"
        "010.0.0.1"
        "1.2.3"
        "1.2.3.4.5"
        ""
        "::1"
        "::ffff:127.0.0.1"
      ];
      expected = lib.replicate 7 false;
    };
    testIPv6Valid = {
      expr = map address.isIPv6 [
        "::"
        "0::"
        "::1"
        "0::1"
        "0:0:0:0:0:0:0:1"
        "0:0:0:0:0:0:0:0"
        "fd00::1"
        "2001:0db8:0000:0000:0000:0000:0000:0001"
        "FE80::1"
        "2001:db8:0:1:1:1:1:1"
      ];
      expected = lib.replicate 10 true;
    };
    testIPv6InvalidAndMappedRejected = {
      expr = map address.isIPv6 [
        "::ffff:127.0.0.1"
        "::ffff:0.0.0.0"
        "::ffff:7f00:1"
        "::ffff:0:0"
        "0:0:0:0:0:ffff:c000:0201"
        "::1::2"
        ":::"
        ":"
        ":1"
        "1:"
        "1:2:3:4::5:6:7:8"
        "12345::1"
        "[::1]"
        "fe80::1%eth0"
        "127.0.0.1"
        ""
      ];
      expected = lib.replicate 16 false;
    };
    testIsLoopback = {
      expr = {
        yes = map address.isLoopback [
          "127.0.0.1"
          "127.0.0.2"
          "127.255.255.254"
          "::1"
          "0::1"
          "0:0:0:0:0:0:0:1"
        ];
        no = map address.isLoopback [
          "0.0.0.0"
          "::"
          "0::"
          "192.0.2.1"
          "fd00::1"
          "::ffff:127.0.0.1"
        ];
      };
      expected = {
        yes = lib.replicate 6 true;
        no = lib.replicate 6 false;
      };
    };
    testIsWildcard = {
      expr = {
        yes = map address.isWildcard [
          "0.0.0.0"
          "::"
          "0::"
          "0:0:0:0:0:0:0:0"
        ];
        no = map address.isWildcard [
          "127.0.0.1"
          "::1"
          "fd00::1"
          "::ffff:0.0.0.0"
        ];
      };
      expected = {
        yes = lib.replicate 4 true;
        no = lib.replicate 4 false;
      };
    };
    testNormalizeIPv6 = {
      expr = map address.normalizeIPv6 [
        "2001:0db8:0000:0000:0000:0000:0000:0001"
        "FE80::1"
        "0::1"
        "0:0:0:0:0:0:0:1"
        "0::"
        "0:0:0:0:0:0:0:0"
        "2001:db8:0:1:1:1:1:1"
        "2001:db8:0:0:1:0:0:1"
        "2001:db8:0:0:1:0:0:0"
        "fe00:0:0:0:0:0:0:0"
      ];
      expected = [
        "2001:db8::1"
        "fe80::1"
        "::1"
        "::1"
        "::"
        "::"
        "2001:db8:0:1:1:1:1:1"
        "2001:db8::1:0:0:1"
        "2001:db8:0:0:1::"
        "fe00::"
      ];
    };
    testIpType = {
      expr = {
        valid = map address.ipType.check [
          "127.0.0.1"
          "::1"
          "fd00::1"
          "0::"
          "fe7f::1"
          "fec0::1"
        ];
        invalid = map address.ipType.check [
          "999.0.0.1"
          "::ffff:127.0.0.1"
          "::ffff:0.0.0.0"
          "::ffff:7f00:1"
          "::1::2"
          "[::1]"
          "fe80::1"
          "febf::1"
          "FE80::1"
          "fe80:0:0:0:0:0:0:1"
        ];
      };
      expected = {
        valid = lib.replicate 6 true;
        invalid = lib.replicate 10 false;
      };
    };
    testCidrType = {
      expr = {
        valid = map address.cidrType.check [
          "127.0.0.1"
          "192.0.2.0/24"
          "0.0.0.0/0"
          "192.0.2.1/32"
          "::1"
          "::/0"
          "fd00::/64"
          "fd00::1/128"
          "fe80::/10"
          "fe80::1/64"
          "fe80::1"
        ];
        invalid = map address.cidrType.check [
          "192.0.2.0/33"
          "fd00::/129"
          "192.0.2.0/08"
          "fd00::/00"
          "192.0.2.0/99999999999999999999"
          "fd00::/99999999999999999999"
          "::ffff:127.0.0.1/128"
          "::ffff:0:0/96"
          "192.0.2.0/"
          "192.0.2.0/24/1"
          "999.0.0.1/24"
          "[::1]/128"
        ];
      };
      expected = {
        valid = lib.replicate 11 true;
        invalid = lib.replicate 12 false;
      };
    };
    testFormatHostPort = {
      expr = [
        (address.formatHostPort "127.0.0.1" 8080)
        (address.formatHostPort "::1" 8080)
        (address.formatHostPort "::" 8080)
        (address.formatUnbracketedHostPort "::1" 60401)
      ];
      expected = [
        "127.0.0.1:8080"
        "[::1]:8080"
        "[::]:8080"
        "::1:60401"
      ];
    };
    testExpandIPv6 = {
      expr = map address.expandIPv6 [
        "fd00::1"
        "::1"
        "::"
        "2001:0db8:0000:0001::000a"
      ];
      expected = [
        "fd00:0:0:0:0:0:0:1"
        "0:0:0:0:0:0:0:1"
        "0:0:0:0:0:0:0:0"
        "2001:db8:0:1:0:0:0:a"
      ];
    };
    testDnsHostnameType = {
      expr = {
        valid = map address.dnsHostnameType.check [
          "localhost"
          "Lsp.Example.Test"
          "node1.example.com"
          "a-b.c2"
        ];
        invalid = map address.dnsHostnameType.check [
          "999.0.0.1"
          "127.0.0.1"
          "foo.123"
          "12345"
          ""
          "-bad.com"
          "bad-.com"
          "bad host"
          "foo..bar"
        ];
      };
      expected = {
        valid = lib.replicate 4 true;
        invalid = lib.replicate 9 false;
      };
    };
  };
in
pkgs.runCommand "address-tests" { } (
  if wrong == [ ] then
    "touch $out"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
