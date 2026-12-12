"""The gateway's half of the protocol test (./default.nix): checks what
ProtocolTest.kt `gen` printed with ../../unlock.py (same key id and
fingerprint, the approval and pairing signatures verify, a changed field
does not) and writes an RFC 8291 push body for the app to decrypt."""

import json
import sys

import unlock as ul

d = json.load(open(sys.argv[1]))
assert ul.key_id(d["spki"]) == d["kid"], "key id differs"
assert ul.fingerprint(d["spki"]) == d["fp"], "fingerprint differs"
msg = ul.approval_message(d["rid"], d["nonce"], d["device"], int(d["expires"]), d["kid"])
assert ul.verify_signature(d["spki"], msg, d["sig"]), "approval signature rejected"
for bad in (ul.approval_message(d["rid"], d["nonce"], "other-device", int(d["expires"]), d["kid"]),
            ul.approval_message(d["rid"], d["nonce"], d["device"], int(d["expires"]) + 1, d["kid"]),
            ul.approval_message("r-other", d["nonce"], d["device"], int(d["expires"]), d["kid"])):
    assert not ul.verify_signature(d["spki"], bad, d["sig"]), "signature verified for a changed field"
push = {"endpoint": d["endpoint"], "p256dh": d["p256dh"], "auth": d["auth"]}
assert ul.verify_signature(d["spki"], ul.pair_message(d["pid"], d["challenge"], d["spki"], push), d["pairSig"]), \
    "pairing signature rejected"
open(sys.argv[2], "wb").write(ul.webpush_encrypt(sys.argv[3].encode(), d["p256dh"], d["auth"]))
print("gateway side: ok")
