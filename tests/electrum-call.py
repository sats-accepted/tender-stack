# electrum-call HOST PORT METHOD [PARAMS]: send one Electrum JSON-RPC request
# over plain TCP, PARAMS a JSON array; print the result as JSON, or the error
# on stderr and exit 1.
import json
import socket
import sys

host, port, method = sys.argv[1], int(sys.argv[2]), sys.argv[3]
params = json.loads(sys.argv[4]) if len(sys.argv) > 4 else []

with socket.create_connection((host, port), timeout=10) as conn:
    request = {"jsonrpc": "2.0", "id": 0, "method": method, "params": params}
    conn.sendall(json.dumps(request).encode() + b"\n")
    reply = json.loads(conn.makefile().readline())

if "error" in reply:
    print(json.dumps(reply["error"]), file=sys.stderr)
    sys.exit(1)
print(json.dumps(reply["result"]))
