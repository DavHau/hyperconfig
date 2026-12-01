# The data API of slot asof (asofd on port 8410) for som's hermes agents
# that read /vault/parquet: every agent in vault-ro (./hermes-agents-data.nix
# without `vault = false`) gets the slot's `asof` CLI (query, status,
# docs --print, coverage; sandboxed), the data-api skill
# (./asof-api-skill) and its own read-only API client token, through
# ../../modules/nixos/slot-api-clients.
#
# Tokens: prompt-free generators asof-api-<agent>; the slot gets
# /var/lib/container-slot/managed/api-clients (lines `<agent> <sha256 hex
# of the token>`), which asofd reads (ASOF_API_CLIENTS_FILE) and serves
# read-only: its write endpoints (verification records, capture deletion,
# resyncs) stay with the slot's own full-rights token. A new agent in
# vault-ro needs `clan vars generate som` before the deploy.
{ lib, ... }:
let
  data = import ./hermes-agents-data.nix;
  vaultReaders = lib.attrNames (lib.filterAttrs (_: a: a.vault or true) data);
in
{
  imports = [ ../../modules/nixos/slot-api-clients ];

  hyper.slotApiClients.asof = {
    slot = "asof";
    port = 8410;
    agents = vaultReaders;
    envPrefix = "ASOF";
    api.enable = true;
    cli = {
      bin = "asof";
      subcommands = [
        "query"
        "status"
        "docs"
        "coverage"
      ];
      # --token: argv is public on som. The rest write files.
      refusedFlags = [
        "--token"
        "--out"
        "--data-root"
        "--write-doc"
        "--check-doc"
      ];
      readPaths = [ "/vault/parquet" ];
      inputFlags = [ "--policy" ];
      urlEnv = "ASOF_URL";
    };
    skill = {
      name = "data-api";
      file = ./asof-api-skill/SKILL.md;
      # Usage lives in /vault/parquet/README.md (asof's own generated
      # docs); the skill only says whether this agent has a token.
      apiOn = ''
        Your environment has `$ASOF_API_URL` and `$ASOF_API_TOKEN` (your
        own read-only client token) for the live API.
      '';
      apiOff = ''
        You have no API token yet: use the files (`--root /vault/parquet`).
      '';
    };
  };
}
