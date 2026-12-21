# som's hermes agents (./hermes-agents.nix) as plain data, because two
# evaluations need it: som runs them, and vit's GPU host
# (../../modules/nixos/hermes-agents-gpu-host.nix) gives each agent with
# `gpu` an account with the same uid that its own key (clan var
# hermes-agent-ssh-<agent>) logs in to. Every som agent is here. Plain
# Nix (builtins only): vit imports it without som's lib.
#
# The uid is the agent's identity on both hosts and its serve ports derive
# from it, so it is pinned and never reused. stefan's and momentum's are
# shared identities owned elsewhere (../../modules/nixos/users/stefan-vault.nix,
# ../../modules/nixos/vault-ids.nix, whose id ladder lists them all); the
# values here must match.
#
# Each agent picks a profile; its flags are the profile's row below, with
# the entry's own flags on top (the exceptions). An agent without a
# profile sets every flag itself. This file's value carries every flag on
# every agent (plus `profile`), so consumers read `a.<flag>` plainly.
#
# | flag       | trusted | guest | untrusted | gives                                            |
# |------------|---------|-------|-----------|--------------------------------------------------|
# | teamclaude | on      | on    | on        | Claude through som's TeamClaude, own client key  |
# | openrouter | on      | on    | off       | the shared OpenRouter key                        |
# | mail       | on      | on    | off       | <agent>@agents.davhau.com (+davhau.com), receive |
# | wallet     | on      | on    | off       | the shared Lightning wallet                      |
# | rea        | on      | on    | off       | REA reverse engineering (MCP, `rea`, Ghidra)     |
# | vault      | on      | off   | off       | /vault/parquet read-only (vault-ro), asof token  |
# | gpu        | on      | off   | off       | an account on vit (GPU jobs, gpu-host skill)     |
# | lan        | off     | off   | off       | LAN, ULA, link-local, multicast, yggdrasil       |
# | slot       | on      | on    | off       | its own container slot (./container-slots.nix)   |
# | publish    | on      | on    | off       | published ports at <port>.<agent>.davhau.fyi     |
#
# Exceptions (Dave's decisions):
#   - dave-hermes (trusted) keeps the LAN.
#   - thaigersprint (trusted): no vault, and so no asof token.
#   - voice (untrusted) keeps vault and its GPU account on vit; no LAN
#     (Home Assistant is the voice gateway's, ../../modules/nixos/voice-gateway).
#   - joe, roman, daniel-meli: no profile (their entries say what they get).
#
# Outside the profiles every agent gets the web tools, its dashboard
# behind pocket-id, p0's Qwen, the vault broker and vault_request.
#
# `vault = false` alone does not lock an agent out: /vault/parquet is
# world-readable on bam, so such an agent's uid also carries a deny ACL on
# bam's /vault (../../modules/nixos/vault-ids.nix; som asserts the list).
#
# `lan = false` refuses the agent's uid every LAN and yggdrasil destination
# on som and vit (hyper.ztEuLanGuard.noLan: ./hermes-agents.nix,
# ../../modules/nixos/hermes-agents-gpu-host.nix) except what it needs:
# its slot, p0, vit's ssh/captcha/OCR, the asof API, sshd forwarding to
# som's loopback only (Hermes Desktop's SSH mode), and the per-agent
# allows declared next to their use (roman's sites, stefan's
# login to the stefan-pq slot). On som's (and vit's) own addresses only
# their own listeners, DNS and the allowlisted local services
# (./hermes-agents.nix, noLan.localPorts/localPortsFor): another
# account's loopback server is no relay.
let
  profiles = rec {
    trusted = {
      teamclaude = true;
      openrouter = true;
      mail = true;
      wallet = true;
      rea = true;
      vault = true;
      gpu = true;
      lan = false;
      slot = true;
      publish = true;
    };
    guest = trusted // {
      vault = false;
      gpu = false;
    };
    untrusted = trusted // {
      openrouter = false;
      mail = false;
      wallet = false;
      rea = false;
      vault = false;
      gpu = false;
      slot = false;
      publish = false;
    };
  };

  agents = {
    stefan = {
      uid = 1002;
      profile = "trusted";
    };
    egg = {
      uid = 1004;
      profile = "trusted";
    };
    dave-hermes = {
      uid = 1005;
      profile = "trusted";
      lan = true;
    };
    momentum = {
      uid = 1100;
      profile = "trusted";
    };
    pinpox = {
      uid = 1104;
      profile = "trusted";
    };
    adam = {
      uid = 1105;
      profile = "trusted";
    };
    j = {
      uid = 1106;
      profile = "trusted";
    };
    willi = {
      uid = 1108;
      profile = "trusted";
    };
    domi = {
      uid = 1109;
      profile = "trusted";
    };
    rti = {
      uid = 1110;
      profile = "trusted";
    };
    chris = {
      uid = 1111;
      profile = "trusted";
    };
    b3x = {
      uid = 1112;
      profile = "trusted";
    };
    thaigersprint = {
      uid = 1114;
      profile = "trusted";
      vault = false;
    };
    daniel = {
      uid = 1117;
      profile = "trusted";
    };
    # Project FPV, shared by dave and adam (./hermes-dashboards.nix).
    fpv = {
      uid = 1120;
      profile = "trusted";
    };
    janine = {
      uid = 1121;
      profile = "trusted";
    };
    wiwo = {
      uid = 1125;
      profile = "trusted";
    };

    wolfgang = {
      uid = 1122;
      profile = "guest";
    };
    anke = {
      uid = 1123;
      profile = "guest";
    };
    amunsen = {
      uid = 1126;
      profile = "guest";
    };

    # Dave's Zulip bot (./davhau-bot.nix): acts on other people's chat.
    davhau-bot = {
      uid = 1124;
      profile = "untrusted";
    };
    # The Voice PE's agent (../../modules/nixos/voice-gateway).
    voice = {
      uid = 1119;
      profile = "untrusted";
      vault = true;
      gpu = true;
    };

    # Dave's agent with nothing beyond the common base (Dave's decision).
    joe = {
      uid = 1113;
      teamclaude = false;
      openrouter = false;
      mail = false;
      wallet = false;
      rea = false;
      vault = false;
      gpu = false;
      lan = false;
      slot = false;
      publish = false;
    };
    # Roman's Home Assistant agent (./roman-home-assistant.nix,
    # ./roman-esphome.nix); his sites' HA and devices are its LAN allows.
    roman = {
      uid = 1116;
      teamclaude = true;
      openrouter = true;
      mail = false;
      wallet = true;
      rea = true;
      vault = false;
      gpu = false;
      lan = false;
      slot = true;
      publish = true;
    };
    # Daniel's second agent: its owner connects a model provider himself.
    daniel-meli = {
      uid = 1118;
      teamclaude = false;
      openrouter = false;
      mail = false;
      wallet = true;
      rea = true;
      vault = false;
      gpu = true;
      lan = false;
      slot = true;
      publish = true;
    };
  };
in
builtins.mapAttrs (
  name: a:
  let
    base =
      if a ? profile then
        profiles.${a.profile} or (throw "hermes-agents-data.nix: ${name}: no profile `${a.profile}`")
      else
        { };
    r = base // a;
    flags = builtins.attrNames profiles.trusted;
    missing = builtins.filter (f: !(r ? ${f})) flags;
    unknown = builtins.filter (
      f:
      !(builtins.elem f (
        flags
        ++ [
          "uid"
          "profile"
        ]
      ))
    ) (builtins.attrNames a);
  in
  if unknown != [ ] then
    throw "hermes-agents-data.nix: ${name}: unknown flags ${toString unknown}"
  else if missing != [ ] then
    throw "hermes-agents-data.nix: ${name} has no profile and leaves unset: ${toString missing}"
  else
    r // { profile = a.profile or null; }
) agents
