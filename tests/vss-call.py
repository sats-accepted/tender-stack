# vss-call URL SECRET BODY: POST hex BODY to URL with signature auth for the
# secp256k1 key SECRET (hex); print the status and the response body in hex.
import hashlib
import sys
import time
import urllib.error
import urllib.request

from coincurve import PrivateKey

# auth-impls/src/signature.rs:21-22 at vss-server 406370659b56.
CONSTANT = b"VSS Signature Authorizer Signing Salt Constant.................."

url, secret, body = sys.argv[1], sys.argv[2], bytes.fromhex(sys.argv[3])
key = PrivateKey(bytes.fromhex(secret))
pubkey = key.public_key.format(compressed=True)
now = str(int(time.time())).encode()
digest = hashlib.sha256(CONSTANT + pubkey + now).digest()
# r and s of a recoverable signature, which libsecp256k1 makes low-S.
sig = key.sign_recoverable(digest, hasher=None)[:64]
auth = pubkey.hex() + sig.hex() + now.decode()

request = urllib.request.Request(
    url, data=body, method="POST", headers={"Authorization": auth}
)
try:
    with urllib.request.urlopen(request, timeout=10) as response:
        print(response.status, response.read().hex())
except urllib.error.HTTPError as error:
    print(error.code, error.read().hex())
