# Prints the SQL that stores the instance's AI provider (./default.nix `ai`)
# for ./guard.sql's ai_default, and with a second triple the image provider
# (ai_image_default). Both hold the shim's address and key (ai-key), the key
# encrypted the way the server reads it (upstream backend/internal/auth/secrets:
# scrypt, AES-256-GCM).
# Usage: ai-default.py <provider> <model> <base url> [<provider> <model> <base url>];
# credentials ai-key, ai-secret.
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


def store(default, table, provider):
    nonce = os.urandom(12)
    sealed = AESGCM(key).encrypt(nonce, credential("ai-key"), None)
    parts = [base64.b64encode(p).decode() for p in (sealed[:-16], nonce, sealed[-16:])]
    print(f"DELETE FROM guard.{default};")
    print(f"INSERT INTO guard.{default} VALUES (" + ", ".join(map(quote, provider + parts)) + ");")
    print(f"INSERT INTO {table} (workspace_id, provider, updated_at) SELECT id, '', now() FROM workspaces")
    print("  ON CONFLICT (workspace_id) DO UPDATE SET updated_at = now();")


store("ai_default", "ai_configs", sys.argv[1:4])
if len(sys.argv) > 4:
    store("ai_image_default", "ai_image_configs", sys.argv[4:7])
else:  # switched off: guests cannot have rows of their own (./front.nix)
    print("DELETE FROM ai_image_configs;")
