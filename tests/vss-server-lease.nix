# Spec: specs/architecture.md: VSS fork schema upgrade/downgrade, store leases, key_seq fencing, and HTTP/TCP keep-alive.
{
  module,
  previous,
  package,
}:
let
  vssCall =
    pkgs:
    pkgs.writers.writePython3Bin "vss-call" {
      libraries = [ pkgs.python3Packages.coincurve ];
    } (builtins.readFile ./vss-call.py);

  keepaliveProbe =
    pkgs:
    pkgs.writers.writePython3Bin "vss-keepalive-probe"
      {
        libraries = [ pkgs.python3Packages.coincurve ];
      }
      ''
        import hashlib
        import http.client
        import re
        import subprocess
        import sys
        import time

        from coincurve import PrivateKey

        # auth-impls/src/signature.rs:21-22 at vss-server 6b123c1731d2.
        CONSTANT = (
            b"VSS Signature Authorizer Signing Salt Constant.................."
        )


        def sign(secret_hex):
            key = PrivateKey(bytes.fromhex(secret_hex))
            pubkey = key.public_key.format(compressed=True)
            now = str(int(time.time())).encode()
            digest = hashlib.sha256(CONSTANT + pubkey + now).digest()
            sig = key.sign_recoverable(digest, hasher=None)[:64]
            return pubkey.hex() + sig.hex() + now.decode()


        port = int(sys.argv[1])
        secret = sys.argv[2]
        body1 = bytes.fromhex(sys.argv[3])
        body2 = bytes.fromhex(sys.argv[4])

        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
        try:
            conn.request(
                "POST",
                "/vss/getLease",
                body=body1,
                headers={
                    "Authorization": sign(secret),
                    "Connection": "keep-alive",
                },
            )
            resp1 = conn.getresponse()
            data1 = resp1.read()
            assert resp1.status == 200, (resp1.status, data1)
            assert (
                resp1.getheader("Connection", "").lower() == "keep-alive"
            ), resp1.getheaders()
            assert (
                resp1.getheader("Keep-Alive", "") == "timeout=5"
            ), resp1.getheaders()
            local_port = conn.sock.getsockname()[1]

            ss_out = subprocess.check_output(
                ["ss", "-tno", f"sport = :{port} and dport = :{local_port}"],
                text=True,
            )
            m = re.search(r"timer:\(keepalive,(\d+(?:\.\d+)?)(ms|sec),", ss_out)
            assert m is not None, ss_out
            scale = 1000.0 if m.group(2) == "ms" else 1.0
            remaining_s = float(m.group(1)) / scale
            assert 0.0 < remaining_s <= 30.0, (remaining_s, ss_out)

            conn.request(
                "POST",
                "/vss/getLease",
                body=body2,
                headers={
                    "Authorization": sign(secret),
                    "Connection": "keep-alive",
                },
            )
            resp2 = conn.getresponse()
            data2 = resp2.read()
            assert resp2.status == 200, (resp2.status, data2)
            assert (
                resp2.getheader("Connection", "").lower() == "keep-alive"
            ), resp2.getheaders()
            assert (
                resp2.getheader("Keep-Alive", "") == "timeout=5"
            ), resp2.getheaders()
            assert conn.sock.getsockname()[1] == local_port, (
                local_port,
                conn.sock.getsockname()[1],
            )

            idle_start = time.monotonic()
            conn.sock.settimeout(45.0)
            eof = conn.sock.recv(1)
            idle_elapsed = time.monotonic() - idle_start
            assert eof == b"", (eof, idle_elapsed)
            assert 25.0 <= idle_elapsed <= 40.0, idle_elapsed
            print(
                f"reused_port={local_port} keepalive_s={remaining_s:.2f} "
                f"idle_close_s={idle_elapsed:.2f}"
            )
        finally:
            conn.close()
      '';
in
{
  name = "vss-server-lease";

  nodes.server =
    {
      lib,
      pkgs,
      ...
    }:
    {
      imports = [ module ];
      services.tender-stack.vss-server.regtest = {
        enable = true;
        inherit package;
      };
      specialisation.previous.configuration.services.tender-stack.vss-server.regtest.package =
        lib.mkForce previous;
      environment.systemPackages = [
        pkgs.iproute2
        (vssCall pkgs)
        (keepaliveProbe pkgs)
      ];
    };

  testScript = ''
    alice = "0100000000000000000000000000000000000000000000000000000000000000"
    owner_a = bytes([0xAA] * 32)
    owner_b = bytes([0xBB] * 32)

    # ErrorCode values in api/src/proto/vss.proto:274-306 at vss-server 6b123c1731d2.
    ERR_CONFLICT = 1
    ERR_INVALID_REQUEST = 2
    ERR_NO_SUCH_KEY = 4
    ERR_LEASE_HELD = 6
    ERR_LEASE_EPOCH_MISMATCH = 7

    # LeaseState values in api/src/proto/vss.proto:309-321.
    STATE_EMPTY = 0
    STATE_UNLEASED_NON_EMPTY = 1
    STATE_HELD = 2
    STATE_RELEASED = 3

    def encode_varint(n):
        if n < 0:
            n &= (1 << 64) - 1
        out = bytearray()
        while n >= 0x80:
            out.append((n & 0x7F) | 0x80)
            n >>= 7
        out.append(n)
        return bytes(out)

    def encode_field_varint(field_no, value):
        return encode_varint((field_no << 3) | 0) + encode_varint(value)

    def encode_field_bytes(field_no, data):
        return encode_varint((field_no << 3) | 2) + encode_varint(len(data)) + data

    def decode_fields(data):
        i = 0
        fields = {}
        while i < len(data):
            tag = 0
            shift = 0
            while True:
                b = data[i]
                i += 1
                tag |= (b & 0x7F) << shift
                if not (b & 0x80):
                    break
                shift += 7
            field_no = tag >> 3
            wire_type = tag & 0x7
            if wire_type == 0:
                val = 0
                shift = 0
                while True:
                    b = data[i]
                    i += 1
                    val |= (b & 0x7F) << shift
                    if not (b & 0x80):
                        break
                    shift += 7
                if val >= (1 << 63):
                    val -= 1 << 64
                fields[field_no] = val
            elif wire_type == 2:
                length = 0
                shift = 0
                while True:
                    b = data[i]
                    i += 1
                    length |= (b & 0x7F) << shift
                    if not (b & 0x80):
                        break
                    shift += 7
                fields[field_no] = data[i : i + length]
                i += length
            else:
                raise ValueError(f"unsupported wire type {wire_type}")
        return fields

    def encode_kv(key, version, value=b"", key_seq=None):
        out = encode_field_bytes(1, key.encode())
        if version != 0:
            out += encode_field_varint(2, version)
        if value:
            out += encode_field_bytes(3, value)
        if key_seq is not None:
            out += encode_field_varint(4, key_seq)
        return out

    def encode_get_object(store_id, key):
        return (
            encode_field_bytes(1, store_id.encode())
            + encode_field_bytes(2, key.encode())
        )

    def encode_put_objects(store_id, items, lease_epoch=None):
        out = encode_field_bytes(1, store_id.encode())
        for item in items:
            out += encode_field_bytes(3, item)
        if lease_epoch is not None:
            out += encode_field_varint(5, lease_epoch)
        return out

    def encode_delete_object(store_id, kv, lease_epoch=None):
        out = encode_field_bytes(1, store_id.encode()) + encode_field_bytes(2, kv)
        if lease_epoch is not None:
            out += encode_field_varint(3, lease_epoch)
        return out

    def encode_get_lease(store_id):
        return encode_field_bytes(1, store_id.encode())

    def encode_acquire_lease(
        store_id, owner_id, force_takeover, allow_create, expected_state, expected_epoch
    ):
        out = encode_field_bytes(1, store_id.encode())
        out += encode_field_bytes(2, owner_id)
        if force_takeover:
            out += encode_field_varint(3, 1)
        if allow_create:
            out += encode_field_varint(4, 1)
        if expected_state != 0:
            out += encode_field_varint(5, expected_state)
        if expected_epoch != 0:
            out += encode_field_varint(6, expected_epoch)
        return out

    def encode_renew_or_release(store_id, owner_id, lease_epoch):
        return (
            encode_field_bytes(1, store_id.encode())
            + encode_field_bytes(2, owner_id)
            + encode_field_varint(3, lease_epoch)
        )

    def decode_error(raw):
        f = decode_fields(raw)
        return f.get(1, 0), f.get(2, b"").decode(errors="replace")

    def decode_get_object(raw):
        kv = decode_fields(decode_fields(raw)[2])
        return kv.get(1, b"").decode(), kv.get(2, 0), kv.get(3, b"")

    def decode_get_lease(raw):
        f = decode_fields(raw)
        return {
            "state": f.get(1, 0),
            "lease_epoch": f.get(2, 0),
            "last_heartbeat_secs": f.get(3),
            "initialized": bool(f.get(4, 0)),
        }

    def decode_acquire_lease(raw):
        f = decode_fields(raw)
        return {
            "lease_epoch": f.get(1, 0),
            "initialized": bool(f.get(2, 0)),
        }

    def call(path, payload):
        status, _, body_hex = (
            server.succeed(
                f"vss-call http://127.0.0.1:18080/vss/{path} {alice} {payload.hex()}"
            )
            .strip()
            .partition(" ")
        )
        return int(status), bytes.fromhex(body_hex)

    def psql(sql):
        return server.succeed(
            f"psql-vss-regtest --tuples-only --no-align --command={sql!r}"
        ).strip()

    def daemon_exe():
        pid = server.succeed("systemctl show -P MainPID vss-server-regtest").strip()
        return server.succeed(f"readlink /proc/{pid}/exe").strip()

    start_all()
    server.wait_for_unit("vss-server-regtest.service")

    with subtest("real upgrade 4063706 -> 6b123c1, downgrade panic, and recovery"):
        server.succeed(
            "systemctl stop vss-server-regtest.service vss-regtest-postgresql.service && "
            "rm -rf /var/lib/vss-regtest-postgresql/*"
        )
        server.succeed(
            "/run/booted-system/specialisation/previous/bin/switch-to-configuration test"
        )
        server.succeed("systemctl start vss-server-regtest.service")
        server.wait_for_unit("vss-server-regtest.service")
        server.wait_for_open_port(18080)
        assert daemon_exe() == "${previous}/bin/vss-server", daemon_exe()

        status, _ = call(
            "putObjects",
            encode_put_objects("legacyStore", [encode_kv("k1", -1, b"k1v1")]),
        )
        assert status == 200, status
        assert psql("SELECT db_version FROM vss_db_version") == "7"
        assert psql("SELECT to_regclass('public.vss_store_leases') IS NULL") == "t"

        server.succeed("/run/booted-system/bin/switch-to-configuration test")
        server.wait_for_unit("vss-server-regtest.service")
        server.wait_for_open_port(18080)
        assert daemon_exe() == "${package}/bin/vss-server", daemon_exe()
        server.succeed(
            "journalctl -u vss-server-regtest.service --no-pager | grep -q 'Applying migration(s) 7 through 8'"
        )
        assert psql("SELECT db_version FROM vss_db_version") == "9"
        assert "7" in psql("SELECT upgrade_from FROM vss_db_upgrades").splitlines()
        assert psql("SELECT to_regclass('public.vss_store_leases')::text") == "vss_store_leases"
        assert psql("SELECT to_regclass('public.vss_key_fences')::text") == "vss_key_fences"

        status, raw = call("getObject", encode_get_object("legacyStore", "k1"))
        assert status == 200 and decode_get_object(raw) == ("k1", 1, b"k1v1"), (status, raw)

        status, raw = call("getLease", encode_get_lease("legacyStore"))
        assert status == 200, (status, raw)
        lease = decode_get_lease(raw)
        assert lease["state"] == STATE_UNLEASED_NON_EMPTY, lease
        assert lease["lease_epoch"] == 0, lease
        assert lease["initialized"] is True, lease

        status, raw = call(
            "acquireLease",
            encode_acquire_lease(
                "legacyStore", owner_a, False, False, STATE_UNLEASED_NON_EMPTY, 0
            ),
        )
        assert status == 409 and decode_error(raw)[0] == ERR_LEASE_HELD, (status, decode_error(raw))

        status, raw = call(
            "acquireLease",
            encode_acquire_lease(
                "legacyStore", owner_a, True, False, STATE_UNLEASED_NON_EMPTY, 0
            ),
        )
        assert status == 200 and decode_acquire_lease(raw) == {
            "lease_epoch": 1,
            "initialized": True,
        }, (status, raw)

        status, raw = call(
            "putObjects",
            encode_put_objects("legacyStore", [encode_kv("k1", -1, b"unfenced")]),
        )
        assert status == 409 and decode_error(raw)[0] == ERR_LEASE_EPOCH_MISMATCH, (
            status,
            decode_error(raw),
        )

        rc, out = server.execute(
            "/run/booted-system/specialisation/previous/bin/switch-to-configuration test"
        )
        assert rc in (0, 4), (rc, out)
        server.wait_until_succeeds("systemctl is-failed vss-server-regtest.service", timeout=90)
        assert (
            server.succeed("systemctl show -P Result vss-server-regtest.service").strip()
            == "start-limit-hit"
        )
        server.succeed(
            "journalctl -u vss-server-regtest.service --no-pager | grep -q 'We do not allow downgrades'"
        )
        assert psql("SELECT db_version FROM vss_db_version") == "9"
        assert psql("SELECT count(*) FROM vss_db WHERE store_id = 'legacyStore' AND key = 'k1'") == "1"
        assert psql("SELECT lease_epoch FROM vss_store_leases WHERE store_id = 'legacyStore'") == "1"

        server.succeed("systemctl reset-failed vss-server-regtest.service")
        server.succeed("/run/booted-system/bin/switch-to-configuration test")
        server.wait_for_unit("vss-server-regtest.service")
        server.wait_for_open_port(18080)
        assert daemon_exe() == "${package}/bin/vss-server", daemon_exe()
        status, raw = call("getObject", encode_get_object("legacyStore", "k1"))
        assert status == 200 and decode_get_object(raw) == ("k1", 1, b"k1v1"), (status, raw)
        status, raw = call("getLease", encode_get_lease("legacyStore"))
        assert status == 200, (status, raw)
        lease = decode_get_lease(raw)
        assert lease["state"] == STATE_HELD and lease["lease_epoch"] == 1 and lease["initialized"] is True, lease

    with subtest("lease lifecycle, key_seq fencing, restart persistence, takeover, and release"):
        status, raw = call("getLease", encode_get_lease("freshStore"))
        assert status == 200, (status, raw)
        lease = decode_get_lease(raw)
        assert lease["state"] == STATE_EMPTY and lease["lease_epoch"] == 0 and lease["initialized"] is False, lease

        status, raw = call(
            "acquireLease",
            encode_acquire_lease("freshStore", owner_a, False, False, STATE_EMPTY, 0),
        )
        assert status == 404 and decode_error(raw)[0] == ERR_NO_SUCH_KEY, (
            status,
            decode_error(raw),
        )

        status, raw = call(
            "acquireLease",
            encode_acquire_lease("freshStore", owner_a, False, True, STATE_EMPTY, 0),
        )
        assert status == 200 and decode_acquire_lease(raw) == {
            "lease_epoch": 1,
            "initialized": False,
        }, (status, raw)

        status, _ = call("renewLease", encode_renew_or_release("freshStore", owner_a, 1))
        assert status == 200, status

        status, _ = call(
            "putObjects",
            encode_put_objects("freshStore", [encode_kv("fk1", 0, b"v1", key_seq=1)], lease_epoch=1),
        )
        assert status == 200, status

        status, raw = call("getLease", encode_get_lease("freshStore"))
        assert status == 200, (status, raw)
        lease = decode_get_lease(raw)
        assert lease["state"] == STATE_HELD and lease["lease_epoch"] == 1 and lease["initialized"] is True, lease

        status, _ = call(
            "putObjects",
            encode_put_objects("freshStore", [encode_kv("fk1", 0, b"v1-retry", key_seq=1)], lease_epoch=1),
        )
        assert status == 200, status
        status, raw = call("getObject", encode_get_object("freshStore", "fk1"))
        assert status == 200 and decode_get_object(raw) == ("fk1", 1, b"v1"), (status, raw)

        status, _ = call(
            "putObjects",
            encode_put_objects("freshStore", [encode_kv("fk1", 1, b"v2", key_seq=2)], lease_epoch=1),
        )
        assert status == 200, status
        status, raw = call("getObject", encode_get_object("freshStore", "fk1"))
        assert status == 200 and decode_get_object(raw) == ("fk1", 2, b"v2"), (status, raw)

        status, raw = call(
            "putObjects",
            encode_put_objects("freshStore", [encode_kv("fk1", 2, b"stale", key_seq=1)], lease_epoch=1),
        )
        assert status == 409 and decode_error(raw)[0] == ERR_CONFLICT, (
            status,
            decode_error(raw),
        )

        status, raw = call(
            "putObjects",
            encode_put_objects("freshStore", [encode_kv("fk1", 2, b"noseq", key_seq=None)], lease_epoch=1),
        )
        assert status == 400 and decode_error(raw)[0] == ERR_INVALID_REQUEST, (
            status,
            decode_error(raw),
        )

        server.succeed("systemctl restart vss-server-regtest.service")
        server.wait_for_unit("vss-server-regtest.service")
        server.wait_for_open_port(18080)
        status, raw = call("getLease", encode_get_lease("freshStore"))
        assert status == 200, (status, raw)
        lease = decode_get_lease(raw)
        assert lease["state"] == STATE_HELD and lease["lease_epoch"] == 1 and lease["initialized"] is True, lease

        status, raw = call(
            "acquireLease",
            encode_acquire_lease("freshStore", owner_b, True, False, STATE_HELD, 1),
        )
        assert status == 200 and decode_acquire_lease(raw) == {
            "lease_epoch": 2,
            "initialized": True,
        }, (status, raw)

        status, raw = call(
            "putObjects",
            encode_put_objects("freshStore", [encode_kv("fk1", -1, b"stale-a", key_seq=3)], lease_epoch=1),
        )
        assert status == 409 and decode_error(raw)[0] == ERR_LEASE_EPOCH_MISMATCH, (
            status,
            decode_error(raw),
        )
        status, raw = call(
            "deleteObject",
            encode_delete_object("freshStore", encode_kv("fk1", -1, key_seq=3), lease_epoch=1),
        )
        assert status == 409 and decode_error(raw)[0] == ERR_LEASE_EPOCH_MISMATCH, (
            status,
            decode_error(raw),
        )
        status, raw = call("renewLease", encode_renew_or_release("freshStore", owner_a, 1))
        assert status == 409 and decode_error(raw)[0] == ERR_LEASE_EPOCH_MISMATCH, (
            status,
            decode_error(raw),
        )

        status, raw = call("getObject", encode_get_object("freshStore", "fk1"))
        assert status == 200 and decode_get_object(raw) == ("fk1", 2, b"v2"), (status, raw)

        status, _ = call(
            "putObjects",
            encode_put_objects("freshStore", [encode_kv("fk1", 2, b"v3", key_seq=1)], lease_epoch=2),
        )
        assert status == 200, status
        status, raw = call("getObject", encode_get_object("freshStore", "fk1"))
        assert status == 200 and decode_get_object(raw) == ("fk1", 3, b"v3"), (status, raw)

        status, _ = call("releaseLease", encode_renew_or_release("freshStore", owner_b, 2))
        assert status == 200, status
        status, raw = call("getLease", encode_get_lease("freshStore"))
        assert status == 200, (status, raw)
        lease = decode_get_lease(raw)
        assert lease["state"] == STATE_RELEASED and lease["lease_epoch"] == 2 and lease["initialized"] is True, lease

        status, raw = call(
            "putObjects",
            encode_put_objects("freshStore", [encode_kv("fk1", -1, b"after-release", key_seq=2)], lease_epoch=2),
        )
        assert status == 409 and decode_error(raw)[0] == ERR_LEASE_EPOCH_MISMATCH, (
            status,
            decode_error(raw),
        )

    with subtest("HTTP/1.1 connection reuse, TCP keep-alive timer, and idle close"):
        cursor = server.succeed(
            "journalctl -u vss-server-regtest.service -n 0 --show-cursor | sed -n 's/^-- cursor: //p'"
        ).strip()
        assert cursor, "empty journal cursor"
        b1 = encode_get_lease("freshStore").hex()
        b2 = encode_get_lease("legacyStore").hex()
        out = server.succeed(f"vss-keepalive-probe 18080 {alice} {b1} {b2}")
        print(f"keepalive_probe: {out.strip()}")
        assert "reused_port=" in out and "idle_close_s=" in out, out
        server.succeed("journalctl --sync")
        journal = server.succeed("journalctl -u vss-server-regtest.service --no-pager")
        assert "Failed to configure TCP keepalive" not in journal, journal
        idle_journal = server.succeed(
            f"journalctl -u vss-server-regtest.service --after-cursor='{cursor}' --no-pager"
        )
        assert (
            "Failed to serve connection: read header from client timeout"
            in idle_journal
        ), idle_journal
        status, raw = call("getLease", encode_get_lease("freshStore"))
        assert status == 200, (status, raw)
  '';
}
