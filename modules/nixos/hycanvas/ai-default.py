# Prints the SQL that stores the instance's AI provider (./default.nix `ai`)
# for ./guard.sql's ai_default, the key encrypted the way the server reads it
# (upstream backend/internal/auth/secrets: scrypt, AES-256-GCM).
# Usage: ai-default.py <provider> <model> <base url>; credentials ai-key, ai-secret.
import base64
import hashlib
import os
import sys

from cryptography.hazmat.primitives.ciphers.aead import AESGCM


def credential(name):
    with open(os.path.join(os.environ["CREDENTIALS_DIRECTORY"], name)) as f:
        return f.read().strip().encode()


def quote(value):
    return "'" + value.replace("'", "''") + "'"


key = hashlib.scrypt(credential("ai-secret"), salt=b"oc-ai-config", n=16384, r=8, p=1, dklen=32)
nonce = os.urandom(12)
sealed = AESGCM(key).encrypt(nonce, credential("ai-key"), None)
parts = [base64.b64encode(p).decode() for p in (sealed[:-16], nonce, sealed[-16:])]
print("DELETE FROM guard.ai_default;")
print("INSERT INTO guard.ai_default VALUES (" + ", ".join(map(quote, sys.argv[1:4] + parts)) + ");")
print("INSERT INTO ai_configs (workspace_id, provider, updated_at) SELECT id, '', now() FROM workspaces")
print("  ON CONFLICT (workspace_id) DO UPDATE SET updated_at = now();")
