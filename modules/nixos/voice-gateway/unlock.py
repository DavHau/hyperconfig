"""Phone approval and spoken one-time codes for the voice gateway's trusted
mode (./gateway.py owns the flow; this file holds the pieces that carry no
state of their own):

  parse_code        6 spoken digits (EN/DE/TH words, digits) -> "407219"
  approval_message  the exact bytes the phone signs
  verify_signature  ECDSA P-256 / SHA-256 over that message (DER signature)
  parse_attestation the Android key attestation chain, recorded at enrollment
  webpush_encrypt   RFC 8291 (aes128gcm) for the UnifiedPush endpoint

Never logged by any caller: codes, nonces, request ids, signatures.
"""

from __future__ import annotations

import base64
import hashlib
import os
import re
import struct
import unicodedata
from dataclasses import dataclass, field
from typing import Optional

from cryptography import x509
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, padding, rsa
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

MESSAGE_PREFIX = "voice-unlock-approve-v1"


def b64u(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def unb64u(s: str) -> bytes:
    s = s.strip()
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def unb64(s: str) -> bytes:
    """Standard or URL-safe base64, padded or not."""
    s = s.strip().replace("-", "+").replace("_", "/")
    return base64.b64decode(s + "=" * (-len(s) % 4))


# ------------------------------------------------------------ spoken codes
_EN = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
_DE = ["null", "eins", "zwei", "drei", "vier", "fünf", "sechs", "sieben", "acht", "neun"]
WORD_DIGITS: dict[str, str] = {w: str(i) for i, w in enumerate(_EN)}
WORD_DIGITS.update({w: str(i) for i, w in enumerate(_DE)})
# STT homophones and spoken variants.
WORD_DIGITS.update({"oh": "0", "o": "0", "nil": "0", "won": "1", "to": "2", "too": "2", "tree": "3",
                    "for": "4", "fore": "4", "ate": "8", "nein": "9", "ein": "1", "eine": "1",
                    "zwo": "2", "funf": "5", "fuenf": "5", "fünf": "5", "sex": "6", "sieb": "7"})
_DOUBLE = {"double": 2, "triple": 3, "doppel": 2, "doppelte": 2}
# Thai digit words (Whisper often writes them without spaces) and Thai digits.
_TH = {"ศูนย์": "0", "สูญ": "0", "หนึ่ง": "1", "เอ็ด": "1", "สอง": "2", "โท": "2", "สาม": "3", "สี่": "4",
       "ห้า": "5", "หก": "6", "เจ็ด": "7", "แปด": "8", "เก้า": "9"}
_TH_RE = re.compile("|".join(sorted(map(re.escape, _TH), key=len, reverse=True)))
_TH_DIGITS = str.maketrans("๐๑๒๓๔๕๖๗๘๙", "0123456789")


def spoken_digits(text: str) -> str:
    """Every digit Dave said, in order: digits, digit words (EN/DE/TH),
    "double four". Other words are skipped."""
    t = unicodedata.normalize("NFC", text or "").lower().translate(_TH_DIGITS)
    t = _TH_RE.sub(lambda m: f" {_TH[m.group(0)]} ", t)
    t = re.sub(r"(?<=\d)[\s.,\-/]+(?=\d)", " ", t)
    out: list[str] = []
    repeat = 1
    for tok in re.findall(r"\d+|[^\W\d_]+", t):
        if tok.isdigit():
            out.extend(tok[0] * repeat + tok[1:])
            repeat = 1
        elif tok in _DOUBLE:
            repeat = _DOUBLE[tok]
        elif tok in WORD_DIGITS:
            out.extend(WORD_DIGITS[tok] * repeat)
            repeat = 1
        else:
            repeat = 1
    return "".join(out)


def parse_code(text: str, length: int = 6) -> Optional[str]:
    """The code if the utterance holds exactly `length` digits, else None."""
    d = spoken_digits(text)
    return d if len(d) == length else None


# Words that may surround a spoken code without making it a sentence.
FILLER = {"the", "code", "is", "its", "it", "s", "my", "and", "uh", "um", "ok", "okay", "please", "yes",
          "der", "die", "ist", "und", "äh", "ähm", "bitte", "ja"}
# Thai has no spaces and its marks split \w tokens: removed as substrings.
_TH_FILLER_RE = re.compile("|".join(map(re.escape, ["ครับ", "ค่ะ", "คะ", "รหัส", "คือ"])))


def code_attempt(text: str) -> tuple[str, bool]:
    """(digits, pure): pure when nothing but digits, digit words and
    FILLER was said. Only a pure utterance counts as a code attempt, so a
    sentence whose words happen to sound like digits ("to", "for") never
    uses one up."""
    t = unicodedata.normalize("NFC", text or "").lower().translate(_TH_DIGITS)
    t = _TH_RE.sub(lambda m: f" {_TH[m.group(0)]} ", t)
    t = _TH_FILLER_RE.sub(" ", t)
    pure = True
    for tok in re.findall(r"\d+|[^\W\d_]+", t):
        if not (tok.isdigit() or tok in WORD_DIGITS or tok in _DOUBLE or tok in FILLER):
            pure = False
            break
    return spoken_digits(text), pure


# -------------------------------------------------------------- signatures
def approval_message(rid: str, nonce: str, device: str, expires: int, key_id: str) -> bytes:
    """What the phone signs: every field the approval binds, newline-joined.
    No field may hold a newline (ids are base64url, device a HA device id)."""
    parts = [MESSAGE_PREFIX, rid, nonce, device, str(int(expires)), key_id]
    if any("\n" in p for p in parts):
        raise ValueError("newline in a signed field")
    return "\n".join(parts).encode()


def pair_message(pid: str, challenge: str, spki: str, push: dict) -> bytes:
    parts = ["voice-unlock-pair-v1", pid, challenge, spki,
             str(push.get("endpoint", "")), str(push.get("p256dh", "")), str(push.get("auth", ""))]
    if any("\n" in p for p in parts):
        raise ValueError("newline in a signed field")
    return "\n".join(parts).encode()


def endpoint_message(kid: str, push: dict, ts: int) -> bytes:
    parts = ["voice-unlock-endpoint-v1", kid, push["endpoint"], push["p256dh"], push["auth"], str(int(ts))]
    if any("\n" in p for p in parts):
        raise ValueError("newline in a signed field")
    return "\n".join(parts).encode()


def load_public_key(spki_b64: str) -> ec.EllipticCurvePublicKey:
    key = serialization.load_der_public_key(unb64(spki_b64))
    if not isinstance(key, ec.EllipticCurvePublicKey) or key.curve.name != "secp256r1":
        raise ValueError("not an EC P-256 key")
    return key


def key_id(spki_b64: str) -> str:
    """Stable id of an enrolled key: SHA-256 of its SPKI, first 16 bytes."""
    return b64u(hashlib.sha256(unb64(spki_b64)).digest()[:16])


def fingerprint(spki_b64: str) -> str:
    """Short form both the app and the confirm page show (XXXX-XXXX-XXXX)."""
    h = hashlib.sha256(unb64(spki_b64)).hexdigest()[:12].upper()
    return "-".join(h[i:i + 4] for i in range(0, 12, 4))


def verify_signature(spki_b64: str, message: bytes, sig_b64: str) -> bool:
    try:
        load_public_key(spki_b64).verify(unb64(sig_b64), message, ec.ECDSA(hashes.SHA256()))
        return True
    except (InvalidSignature, ValueError, TypeError):
        return False


# ------------------------------------------------------- key attestation
ATTESTATION_OID = x509.ObjectIdentifier("1.3.6.1.4.1.11129.2.1.17")
SECURITY_LEVEL = {0: "software", 1: "tee", 2: "strongbox"}
BOOT_STATE = {0: "verified", 1: "self-signed", 2: "unverified", 3: "failed"}


def _der(buf: bytes, i: int) -> tuple[int, int, int, int]:
    """(tag number, constructed|class bits, content start, content end)."""
    first = buf[i]
    i += 1
    tag = first & 0x1F
    if tag == 0x1F:
        tag = 0
        while True:
            b = buf[i]
            i += 1
            tag = (tag << 7) | (b & 0x7F)
            if not b & 0x80:
                break
    ln = buf[i]
    i += 1
    if ln & 0x80:
        n = ln & 0x7F
        ln = int.from_bytes(buf[i:i + n], "big")
        i += n
    return tag, first & 0xE0, i, i + ln


def _children(buf: bytes, start: int, end: int) -> list[tuple[int, int, int, int]]:
    out = []
    i = start
    while i < end:
        tag, cls, s, e = _der(buf, i)
        out.append((tag, cls, s, e))
        i = e
    return out


def _int(buf: bytes, s: int, e: int) -> int:
    return int.from_bytes(buf[s:e], "big", signed=True)


def _auth_list(buf: bytes, s: int, e: int) -> dict:
    """The AuthorizationList fields we record (explicitly tagged)."""
    out: dict = {}
    for tag, cls, cs, ce in _children(buf, s, e):
        if cls & 0xC0 != 0x80:
            continue
        inner = _children(buf, cs, ce)
        if not inner:
            continue
        itag, _icls, is_, ie = inner[0]
        if tag == 503:
            out["noAuthRequired"] = True
        elif tag == 504:
            out["userAuthType"] = _int(buf, is_, ie)
        elif tag == 505:
            out["authTimeout"] = _int(buf, is_, ie)
        elif tag == 704:  # RootOfTrust
            r = _children(buf, is_, ie)
            if len(r) >= 3:
                out["verifiedBootKey"] = buf[r[0][2]:r[0][3]].hex()
                out["deviceLocked"] = buf[r[1][2]:r[1][3]] != b"\x00"
                out["verifiedBootState"] = BOOT_STATE.get(_int(buf, r[2][2], r[2][3]), "?")
        elif tag == 706:
            out["osPatchLevel"] = _int(buf, is_, ie)
    return out


def _verify_cert(cert: x509.Certificate, issuer: x509.Certificate) -> None:
    pub = issuer.public_key()
    if isinstance(pub, rsa.RSAPublicKey):
        pub.verify(cert.signature, cert.tbs_certificate_bytes, padding.PKCS1v15(),
                   cert.signature_hash_algorithm)
    elif isinstance(pub, ec.EllipticCurvePublicKey):
        pub.verify(cert.signature, cert.tbs_certificate_bytes, ec.ECDSA(cert.signature_hash_algorithm))
    else:
        raise ValueError("unsupported issuer key")


def parse_attestation(chain_b64: list[str], spki_b64: str, challenge: bytes,
                      trusted_roots: tuple[str, ...] = ()) -> dict:
    """Check and summarise an Android key attestation chain (leaf first).

    Raises ValueError when the chain contradicts the enrollment (another
    key, another challenge, broken signatures). Returns what it found;
    `rootTrusted` says whether the root's SPKI SHA-256 is in
    trusted_roots (Google's hardware attestation roots). The caller
    decides whether an untrusted root is acceptable (we record it).
    """
    certs = [x509.load_der_x509_certificate(unb64(c)) for c in chain_b64]
    if not certs:
        raise ValueError("empty chain")
    leaf_spki = certs[0].public_key().public_bytes(serialization.Encoding.DER,
                                                   serialization.PublicFormat.SubjectPublicKeyInfo)
    if leaf_spki != unb64(spki_b64):
        raise ValueError("attestation is for another key")
    for cert, issuer in zip(certs, certs[1:]):
        try:
            _verify_cert(cert, issuer)
        except (InvalidSignature, ValueError) as e:
            raise ValueError(f"chain signature: {e}") from e
    root = certs[-1]
    try:
        _verify_cert(root, root)
    except (InvalidSignature, ValueError):
        raise ValueError("root is not self-signed")
    root_spki = hashlib.sha256(root.public_key().public_bytes(
        serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)).hexdigest()
    try:
        ext = certs[0].extensions.get_extension_for_oid(ATTESTATION_OID).value.value
    except x509.ExtensionNotFound:
        raise ValueError("no attestation extension on the leaf")
    _t, _c, s, e = _der(ext, 0)
    f = _children(ext, s, e)
    if len(f) < 8:
        raise ValueError("short KeyDescription")
    got_challenge = ext[f[4][2]:f[4][3]]
    if got_challenge != challenge:
        raise ValueError("attestation challenge mismatch")
    tee = _auth_list(ext, f[7][2], f[7][3])
    return {
        "attestationVersion": _int(ext, f[0][2], f[0][3]),
        "attestationSecurityLevel": SECURITY_LEVEL.get(_int(ext, f[1][2], f[1][3]), "?"),
        "keymasterSecurityLevel": SECURITY_LEVEL.get(_int(ext, f[3][2], f[3][3]), "?"),
        "hardwareEnforced": tee,
        "rootSpkiSha256": root_spki,
        "rootTrusted": root_spki in trusted_roots,
    }


# ---------------------------------------------------------------- web push
@dataclass
class PushTarget:
    endpoint: str
    p256dh: str  # the app's uncompressed P-256 point, base64url
    auth: str    # 16-byte auth secret, base64url
    extra: dict = field(default_factory=dict)


def webpush_encrypt(plaintext: bytes, p256dh_b64: str, auth_b64: str,
                    salt: Optional[bytes] = None,
                    sender: Optional[ec.EllipticCurvePrivateKey] = None) -> bytes:
    """RFC 8291 message encryption, RFC 8188 aes128gcm framing, one record."""
    ua_pub_bytes = unb64u(p256dh_b64)
    auth = unb64u(auth_b64)
    ua_pub = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), ua_pub_bytes)
    sender = sender or ec.generate_private_key(ec.SECP256R1())
    as_pub = sender.public_key().public_bytes(serialization.Encoding.X962,
                                              serialization.PublicFormat.UncompressedPoint)
    shared = sender.exchange(ec.ECDH(), ua_pub)
    ikm = HKDF(hashes.SHA256(), 32, auth, b"WebPush: info\x00" + ua_pub_bytes + as_pub).derive(shared)
    salt = salt or os.urandom(16)
    cek = HKDF(hashes.SHA256(), 16, salt, b"Content-Encoding: aes128gcm\x00").derive(ikm)
    nonce = HKDF(hashes.SHA256(), 12, salt, b"Content-Encoding: nonce\x00").derive(ikm)
    record = plaintext + b"\x02"  # last-record delimiter, no padding
    rs = 4096
    if len(record) + 16 > rs:
        raise ValueError("push payload too large")
    body = AESGCM(cek).encrypt(nonce, record, None)
    return salt + struct.pack("!IB", rs, len(as_pub)) + as_pub + body


def webpush_decrypt(body: bytes, ua_priv: ec.EllipticCurvePrivateKey, auth_b64: str) -> bytes:
    """The receiving side (tests only)."""
    salt, rs, idlen = body[:16], struct.unpack("!I", body[16:20])[0], body[20]
    as_pub_bytes = body[21:21 + idlen]
    ct = body[21 + idlen:]
    ua_pub_bytes = ua_priv.public_key().public_bytes(serialization.Encoding.X962,
                                                     serialization.PublicFormat.UncompressedPoint)
    as_pub = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), as_pub_bytes)
    shared = ua_priv.exchange(ec.ECDH(), as_pub)
    ikm = HKDF(hashes.SHA256(), 32, unb64u(auth_b64),
               b"WebPush: info\x00" + ua_pub_bytes + as_pub_bytes).derive(shared)
    cek = HKDF(hashes.SHA256(), 16, salt, b"Content-Encoding: aes128gcm\x00").derive(ikm)
    nonce = HKDF(hashes.SHA256(), 12, salt, b"Content-Encoding: nonce\x00").derive(ikm)
    assert rs >= 18
    rec = AESGCM(cek).decrypt(nonce, ct, None)
    return rec.rstrip(b"\x00")[:-1]
