# som's hermes agents on hyperhermes (services.hyperhermes, the ./hyperhermes
# flake): one login account per agent, the gateway and dashboard natively
# as that account, state under /var/lib/hermes/<agent>/state. Entries here
# carry what differs per agent; the uids are in ./hermes-agents-data.nix,
# which vit's GPU host reads too (roman's, kept out of it, in its entry).
# Who signs in to which agent's dashboard, and the front door:
# ./hermes-dashboards.nix. The brain:
# ./hermes-inference.nix.
#
# Site shape on top of hyperhermes, per agent:
#   - reader on /vault/parquet (`vault-ro`, ../../modules/nixos/vault-ids.nix),
#     unless its data entry says `vault = false`,
#   - its own ssh key (clan var hermes-agent-ssh-<agent>,
#     hyperhermes.nixosModules.clan) for vit, the GPU host, where it has an
#     account of the same uid (../../modules/nixos/hermes-agents-gpu-host.nix)
#     and which the gpu-host skill teaches,
#   - the web dashboard at https://<agent>.<domain>/ (hyperhermes'
#     dashboards, behind the clan's pocket-id: hyper.oidc) and 10
#     published loopback ports at https://<port>.<agent>.<domain>/
#     (hyperhermes' publish),
#   - the web tools (hyperhermes.nixosModules.browser).
#
# Messengers (Telegram, ...) are not declared here: each agent's owner
# connects them on the Channels page of the agent's dashboard. Zulip, which
# hermes has no channel of its own for, is declared per agent
# (hyperhermes' nixosModules.zulip; davhau-bot: ./davhau-bot.nix).
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  # Agents on Claude Opus 5.5 through TeamClaude (see the mkMerge below).
  opusAgents = [
    "adam"
    "anke"
    "chris"
    "daniel"
    "dave-hermes"
    "davhau-bot"
    "domi"
    "egg"
    "fpv"
    "j"
    "janine"
    "momentum"
    "pinpox"
    "rti"
    "roman"
    "stefan"
    "thaigersprint"
    "willi"
    "wiwo"
    "wolfgang"
  ];
  data = import ./hermes-agents-data.nix;
  # Agents in vault-ro: all but those marked `vault = false`.
  vaultReaders = lib.filterAttrs (_: a: a.vault or true) data;
  # Agents with an account on vit: all but those marked `gpu = false`.
  gpuUsers = lib.filterAttrs (_: a: a.gpu or true) data;
  dashboards = import ./hermes-dashboards.nix;
  # The clan sshd instance fills root's list; accounts without keys of their
  # own reuse it.
  adminKeys = config.users.users.root.openssh.authorizedKeys.keys;

  gpuHost = "vit.d";
  gpuSkill = inputs.hyperhermes.lib.mkAgentSkill pkgs {
    name = "gpu-host";
    src = lib.fileset.toSource {
      root = ./hermes-gpu-skill;
      fileset = ./hermes-gpu-skill/SKILL.md;
    };
  };
  # dave-hermes only: photos of the living-room TV through vit's webcam
  # (../../modules/nixos/webcam-snap, enabled in ../vit/configuration.nix).
  tvCameraSkill = inputs.hyperhermes.lib.mkAgentSkill pkgs {
    name = "tv-camera";
    src = lib.fileset.toSource {
      root = ./hermes-tv-camera-skill;
      fileset = ./hermes-tv-camera-skill/SKILL.md;
    };
  };
  # Where files go (small backed-up ~, large unbacked ~/scratch; see
  # ../../modules/nixos/entity-storage).
  storageSkill = inputs.hyperhermes.lib.mkAgentSkill pkgs {
    name = "storage";
    src = lib.fileset.toSource {
      root = ../../modules/nixos/toolchain-cache-dirs/storage-skill;
      fileset = ../../modules/nixos/toolchain-cache-dirs/storage-skill/SKILL.md;
    };
  };
in
{
  imports = [
    inputs.hyperhermes.nixosModules.core
    inputs.hyperhermes.nixosModules.exposure
    inputs.hyperhermes.nixosModules.sso
    inputs.hyperhermes.nixosModules.dashboards
    # vault_request: an agent asks its owner for a missing card, login or
    # address through a one-time link behind its dashboard's sign-in.
    inputs.hyperhermes.nixosModules.vault-request
    # Voice notes of every agent: one shared Whisper large-v3-turbo on
    # som's CPU, language among en/de/th (services.hyperhermes.stt below).
    inputs.hyperhermes.nixosModules.stt
    inputs.hyperhermes.nixosModules.clan
    # rsync uploads from other machines into agents' workspaces
    ../../modules/nixos/agent-upload
    ./hermes-inference.nix
    # dave-hermes's HA token for the TV rack plug.
    ./dave-hermes-ha.nix
    # dave-hermes works on nmm in the asof-agents slot: `ssh asof-agents` as
    # `agent`, one static skill in its hermes profile `nmm`.
    ./dave-hermes-nmm.nix
    # The vault readers' `asof` CLI and data-api skill (slot asof's API).
    ./asof-api.nix
    # Dave's location (OwnTracks via cm-pi's HA) for infra and dave-hermes.
    ../../modules/nixos/owntracks/agents.nix
    inputs.hyperhermes.nixosModules.browser
    ../../modules/nixos/searxng-canary
    # The agents' opt-in residential proxy (Evomi, via Mullvad), and
    # SearXNG's general engines through it.
    ../../modules/nixos/residential-proxy
    # Nightly borg backup of the agents' homes and state to nas.
    ../../modules/nixos/hermes-agents-backup
    inputs.hyperhermes.nixosModules.publish
    inputs.hyperhermes.nixosModules.android-apps
    inputs.hyperhermes.nixosModules.wallet
    # The infra-space agent's mailbox and browser, from the modules
    # above (web signups).
    ../../modules/nixos/infra-space/agent-tools.nix
    # REA reverse engineering for every agent below: its MCP server, the
    # `rea` CLI with Ghidra and the other analysis tools, its skill.
    inputs.hyperhermes.nixosModules.rea
    # stefan's account (uid, vault-ro) is shared with vit.
    ../../modules/nixos/users/stefan-vault.nix
    # Agents with `teamclaude.enable` reach Claude through som's TeamClaude.
    inputs.hyperhermes.nixosModules.teamclaude
    # Zulip as an agent's chat front-end and tools (davhau-bot).
    inputs.hyperhermes.nixosModules.zulip
    # Agents' forge API logins (`tea`), e.g. davhau-bot's on git.geninf.io.
    ../../modules/nixos/hermes-agent-forges.nix
    # davhau-bot's Zulip and Gitea access.
    ./davhau-bot.nix
  ];

  # The infra agent delegates browsing to children (they inherit its toolsets).
  hyper.infraSpace.agentTools.browser = true;

  # Claude subscription OAuth for every agent (hermes-claude-auth; the
  # module is imported in ./configuration.nix).
  services.hyperhermes.claudeAuth.enable = true;

  # som's TeamClaude (../../modules/nixos/teamclaude-gateway). Each agent
  # routed through it is a static gateway client of its own name, keyed by
  # its per-machine clan var teamclaude-hermes-<agent> (minted by
  # hyperhermes' clan module), so its usage is booked under the agent's
  # name in `teamclaude status` and dropping the flag revokes it on the
  # next deploy without touching any other client.
  services.hyperhermes.teamclaude.gatewayUrl = "https://teamclaude.davhau.com";
  hyper.teamclaudeGateway.clientKeys = lib.mapAttrs (
    name: _: inputs.hyperhermes.lib.clan.teamclaudeGenerator name
  ) (lib.filterAttrs (_: a: a.teamclaude.enable) config.services.hyperhermes.agents);

  # One shared phoenixd Lightning wallet for the agents with wallet.enable
  # (the data file's, unless `wallet = false`, and roman's).
  services.hyperhermes.wallet.enable = true;

  services.hyperhermes.agents = lib.mkMerge [
    (lib.mapAttrs (_: a: { inherit (a) uid; }) data)
    (lib.mapAttrs (_: _: { wallet.enable = true; }) (lib.filterAttrs (_: a: a.wallet or true) data))
    (lib.mapAttrs (_: _: { rea.enable = true; }) (lib.filterAttrs (_: a: a.rea or true) data))
    # The gpu-host skill: the agents with an account on vit.
    (lib.mapAttrs (_: _: { skillDirs = [ "${gpuSkill}/share/skills" ]; }) gpuUsers)
    # Claude Opus 5.5 through TeamClaude, thinking at medium, for every
    # agent but daniel-meli (Melious), b3x (Codex), voice (spoken replies)
    # and joe (Dave, 2026-11-20). initialModel seeds only a config without a
    # model (it replaces p0's Qwen seed, ./hermes-inference.nix); agents
    # that already had one were switched once by hand in their state
    # config.yaml (`model:` = anthropic/claude-opus-5-5).
    (lib.genAttrs opusAgents (_: {
      teamclaude.enable = true;
      initialModel = {
        provider = "anthropic";
        default = "claude-opus-5-5";
      };
      settings.agent.reasoning_effort = "medium";
    }))
    {
      # Account and description from users/stefan-vault.nix.
      stefan = { };

      pinpox = {
        description = "pinpox - hermes agent, read-only vault consumer";
        sshKeys = [
          # github.com/pinpox.keys (fetched 2026-09-22)
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILSJJs01RqXS6YE5Jf8LUJoJVBxFev3R18FWXJyLeYJE pinpox"
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAKact4Wb6MmbpIW1rBocXP5Knrn7zJeXmIafykQe5Ke pinpox"
          "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBFh6rVY1K340DICKUa7jVOsoZcbD8SzEUFZlXDUX1lSRC4KiRz3MTwvV6PLVIlC17yOVgfDmx+5qgRa6iowN8nI= pinpox"
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAnbhSKvtaQVPAyvv+lHCx+At0Gm3yA8jmSgUxsIgN3s pinpox"
          "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBCdOfrnazSXp7ZmHcePXSd4leP3Qafr4fmDr3w+AxwRChSn1zzLPjV8CvD/PdMU7jQA0HS/1ItREurmZCKS/ZnQ= pinpox"
          "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIGzA1cg3xTlrzYrEY9CNBiWqu6axpaMBaJfHqZQvB4RHAAAABHNzaDo= pinpox"
          "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBCTwBH0KIRE+9SC4n7hRAGAA7Lf/+PuCHFZzZDajy9lmYrcQdvD5SgP6Q5OikUxycniI0Zse5Xeitq9qkJNg6Lw= pinpox"
        ];
        openrouter = true;
      };

      adam = {
        description = "adam - hermes agent, read-only vault consumer";
        sshKeys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICwDM+8310VQgkMpUu1Oz+ihDBBfCZ/akKMmUIPLgevR adambartnik@Adams-MacBook-Pro-2"
        ];
        # Claude through the TeamClaude gateway, as client `adam`.
        teamclaude.enable = true;
      };

      j = {
        description = "j - hermes agent, read-only vault consumer";
        sshKeys = [
          # j's GitHub keys (fetched 2026-09-25)
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOirp5rceowRPLnkCT2/vlTPgxtRWPeKdMIPnJ7ixJfi j"
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOEkNzWyFiIeI3dtF5nteYbwsvQTpBUdJ5Ona3Hne0wf j"
          "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAINh8AcDMFJ9YqXfZoCWp7qOBVBRYD0raLeo7oetwBcwDAAAABHNzaDo= j"
          "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIOtVR8T3XmFOIgHNpu5sHJg50ujmKCKER2OZOY2oynL+AAAABHNzaDo= j"
        ];
      };

      willi = {
        description = "willi - hermes agent";
        sshKeys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJShRmVEINmRgiXrhpVINJZGw7ZJq3HcCk8kmDM+1B3x reuss@PCBüro"
        ];
      };

      # domi: logs in with the admin keys until he has keys of his own.
      domi = {
        description = "domi - hermes agent";
        sshKeys = adminKeys;
        openrouter = true;
      };

      rti = {
        description = "rti - hermes agent";
        sshKeys = [
          # github.com/rti.keys (fetched 2026-10-02)
          "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIFT8SLyvX8PKh4Gm+hPb8XrSyXSdHnsF6uWDo8G28WUFAAAABHNzaDo= rti"
          "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIO/KhqU4po6beEkEDFE7ncoLHNwkR+Or+SDXXnZJ/1djAAAABHNzaDo= rti"
          "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIGqhMxHJMNbzSFv9BjPKlpNcQqumDK2q+dvGrhbkJx4gAAAABHNzaDo= rti"
        ];
      };

      chris = {
        description = "chris - hermes agent";
        sshKeys = [
          "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQCyDZ+BWILWGSvZ2ArfmNy50tTuBvFw22eyGFUnmuSCvadHrSPsN67q3iVQ66E5OWqOg4luY4Noq+HkMI0/AG+Y89Fp/2U1B6LETVxV8c70gZXEltiPFhx/BcW737pGMUgHwf22On2Dh9rCZpzPjyMYqF7SJNaoUFEnKntPR97gJhzrGTNggE/Td3piHDcze7WFrFfdlbmMy8COIk2aZ0C7+Wy1D1DE06z54yIZIaelBWJrujeqxP09yDiRlSNEZgNVu/AyzsGoQFwUP9nhjG7PEhvQrWAmlQDxPJRIahLxrrBEl0QOnnAup1gf9OUuxb39WDzN6ejJy3GkcwiAfhfr chris"
        ];
      };

      b3x = {
        description = "b3x - hermes agent";
        sshKeys = [
          # github.com/theanxy.keys (fetched 2026-10-19)
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIL98qbBMVca+vmDMSGYTIQVqncMSTrJZlMLXL430UFaJ theanxy"
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIM4W5V2wnXVKvbablE7CM4soDYfdqA7DUbB/04VzrN1r theanxy"
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAlGX2PY0MKopFzB280bqIXo7SpNKntS0aLbWgLivCKJ wojtek@wojtek14-2.local"
        ];
      };

      # egg (fabien, github.com/allouis).
      egg = {
        sshKeys = [
          # github.com/allouis.keys (fetched 2026-09-09)
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBcx+vaa7+HgTcP0tpFpgs4SpzoViy8/fERFL6YWBfb0 allouis"
        ];
      };

      # dave's agent, in its OWN account, not the dave login: the agent is
      # untrusted and native mode gives it everything the owning uid has.
      dave-hermes = {
        description = "dave's hermes agent";
        sshKeys = adminKeys;
        # Claude through the TeamClaude gateway, not a login of its own.
        teamclaude.enable = true;
        # The shared OpenRouter key as OPENROUTER_API_KEY (./hermes-inference.nix).
        openrouter = true;
        # Photos of the living-room TV through vit's webcam (dave-hermes only).
        skillDirs = [ "${tvCameraSkill}/share/skills" ];
      };

      # joe: dave's former amy microVM agent (hermes-grmpf), its state and
      # workspace copied over when amy's microVM was retired. Untrusted like
      # dave-hermes, so its own account; dave signs in to its dashboard.
      joe = {
        description = "joe - dave's hermes agent (ex amy microVM)";
        sshKeys = adminKeys;
      };

      # thaigersprint: no vault access (./hermes-agents-data.nix); logs in
      # with the admin keys, dave signs in to its dashboard and dials it
      # from hermes-desktop.
      thaigersprint = {
        description = "thaigersprint - hermes agent, no vault access";
        sshKeys = adminKeys;
        # Claude through the TeamClaude gateway, as client `thaigersprint`
        # (not a Claude subscription login of its own: those hit the
        # account's rate limit).
        teamclaude.enable = true;
      };

      # fpv: Project FPV, shared by dave and adam. Both own it
      # (./hermes-dashboards.nix lists both accounts): each signs in to its
      # dashboard and serve ports with his own pocket-id account, and either
      # confirms its mail allowlist requests; ssh with dave's admin keys and
      # adam's key.
      fpv = {
        description = "fpv - Project FPV, dave's and adam's shared agent";
        sshKeys = adminKeys ++ config.services.hyperhermes.agents.adam.sshKeys;
        # Claude through the TeamClaude gateway, as client `fpv`.
        teamclaude.enable = true;
        # The shared OpenRouter key as OPENROUTER_API_KEY (./hermes-inference.nix).
        openrouter = true;
      };

      # roman: Roman's agent for his two Home Assistant instances (MCP:
      # ./roman-home-assistant.nix). Not in ./hermes-agents-data.nix:
      # no vault-ro or account on vit, so its uid is pinned here
      # (../../modules/nixos/vault-ids.nix, which also keeps it off bam's
      # /vault); wallet and REA set here instead. No keys of Roman's known
      # yet, so no ssh login; he signs in to its dashboard.
      roman = {
        uid = 1116;
        description = "roman - hermes agent, Home Assistant";
        sshKeys = [ ];
        mail.enable = false;
        # The shared Lightning wallet and REA, as the data-file agents'.
        wallet.enable = true;
        rea.enable = true;
        # Claude through the TeamClaude gateway, as client `roman`.
        teamclaude.enable = true;
        # The shared OpenRouter key as OPENROUTER_API_KEY (./hermes-inference.nix).
        openrouter = true;
      };

      # daniel: Daniel's agent, read-only vault consumer.
      daniel = {
        description = "daniel - hermes agent, read-only vault consumer";
        sshKeys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIO5mN7psSjBGRYcbYtxEt0UHp+1OuyyqPxtKa2vI8kf3 davhau-hermes"
        ];
        # Claude through the TeamClaude gateway, as client `daniel`.
        teamclaude.enable = true;
        # The shared OpenRouter key as OPENROUTER_API_KEY (./hermes-inference.nix).
        openrouter = true;
      };

      # janine: Janine's agent, read-only vault consumer, no LAN
      # (`lan = false` in ./hermes-agents-data.nix). Logs in with Daniel's
      # key (the `daniel` entry's, referenced, not copied); she uses the
      # dashboard. Claude Opus 5.5 through TeamClaude as her seed-once
      # default model, thinking at medium.
      janine = {
        description = "janine - hermes agent, read-only vault consumer";
        sshKeys = config.services.hyperhermes.agents.daniel.sshKeys;
        # Claude through the TeamClaude gateway, as client `janine`.
        teamclaude.enable = true;
      };

      # wolfgang, anke: Wolfgang's and Anke's agents. Wallet and REA; no
      # vault, GPU account on vit or LAN (./hermes-agents-data.nix). No ssh
      # keys: each uses the dashboard. Claude through TeamClaude (own
      # client), the shared OpenRouter key, and Claude Opus 5.5 as the
      # seed-once default model, thinking at medium (as janine's).
      wolfgang = {
        description = "wolfgang - Wolfgang's hermes agent, no vault access";
        # None: Wolfgang uses the dashboard.
        sshKeys = [ ];
        # Claude through the TeamClaude gateway, as client `wolfgang`.
        teamclaude.enable = true;
        # The shared OpenRouter key as OPENROUTER_API_KEY (./hermes-inference.nix).
        openrouter = true;
      };
      anke = {
        description = "anke - Anke's hermes agent, no vault access";
        # None: Anke uses the dashboard.
        sshKeys = [ ];
        # Claude through the TeamClaude gateway, as client `anke`.
        teamclaude.enable = true;
        # The shared OpenRouter key as OPENROUTER_API_KEY (./hermes-inference.nix).
        openrouter = true;
      };

      # wiwo: Wiwo's agent, read-only vault consumer with a GPU account on
      # vit, wallet and REA, no LAN (./hermes-agents-data.nix). No ssh keys:
      # Wiwo uses the dashboard. Claude through TeamClaude (own client), the
      # shared OpenRouter key, and Claude Opus 5.5 as the seed-once default
      # model, thinking at medium (opusAgents above).
      wiwo = {
        description = "wiwo - Wiwo's hermes agent, read-only vault consumer";
        # None: Wiwo uses the dashboard.
        sshKeys = [ ];
        # Claude through the TeamClaude gateway, as client `wiwo`.
        teamclaude.enable = true;
        # The shared OpenRouter key as OPENROUTER_API_KEY (./hermes-inference.nix).
        openrouter = true;
      };

      # davhau-bot: Dave's bot on the geninf Zulip with Gitea access on
      # git.geninf.io (./davhau-bot.nix). It acts on other people's chat
      # content, so no vault, wallet, REA, GPU account on vit or LAN
      # (./hermes-agents-data.nix). ssh with Dave's admin keys. Web search,
      # extract and the Camofox browser stay (hyperhermes' per-agent
      # browser.enable would drop all web tools, not only the browser).
      davhau-bot = {
        description = "davhau-bot - Dave's Zulip bot on zulip.geninf.io with Gitea access on git.geninf.io";
        sshKeys = adminKeys;
        mail.enable = false;
      };

      # daniel-meli: a second agent of Daniel's. In
      # ./hermes-agents-data.nix for its GPU account on vit, but without
      # vault-ro (../../modules/nixos/vault-ids.nix denies it bam's /vault);
      # wallet and REA. No TeamClaude or OpenRouter key: its owner connects
      # a model provider himself.
      daniel-meli = {
        description = "daniel-meli - hermes agent, no vault access";
        sshKeys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIO5mN7psSjBGRYcbYtxEt0UHp+1OuyyqPxtKa2vI8kf3 davhau-hermes"
        ];
        mail.enable = false;
      };

      # voice: the Voice PE's untrusted agent (../../modules/nixos/voice-gateway
      # routes Home Assistant's Assist turns to its api_server). Home
      # Assistant through HA's MCP server as the non-admin HA user
      # voice-agent; vault-ro, GPU on vit; no ssh login, wallet, REA, mail
      # or fleet access. p0's Qwen as its model (seeded by
      # ./hermes-inference.nix), thinking off; Claude through TeamClaude
      # selectable.
      voice = {
        description = "voice - Voice PE agent (untrusted), Home Assistant";
        # Spoken replies, so no thinking: reasoning_effort none (the gateway
        # also sends it per request) and Qwen's chat template told not to
        # reason (p0 enables it for every other agent: ./hermes-inference.nix).
        settings.agent.reasoning_effort = "none";
        settings.providers.p0.extra_body.chat_template_kwargs.enable_thinking = false;
        # No ssh keys: dave reaches it only through its dashboard, in the
        # isolated "Hermes (voice)" app (../../modules/nixos/dave-desktop/isolated-apps.nix).
        mail.enable = false;
        # Claude through TeamClaude stays selectable (/model).
        teamclaude.enable = true;
      };

      # momentum: OpenRouter brain, and a Telegram bot in ONE group chat where
      # several allow-listed people prompt it (connected on its dashboard).
      # Identity (uid 1100, vault-ro) in ../../modules/nixos/vault-ids.nix;
      # logs in with the admin keys until the consumer has one of their own.
      momentum = {
        sshKeys = adminKeys;
        openrouter = true;
        # In the room the bot answers only when addressed (@mention, reply,
        # or a wake word of its TELEGRAM_MENTION_PATTERNS).
        environment.TELEGRAM_REQUIRE_MENTION = "true";
      };
    }
  ];

  users.users = lib.mkMerge [
    # vault readers, as every login on the wg-vault clients.
    (lib.mapAttrs (_: _: { extraGroups = [ "vault-ro" ]; }) vaultReaders)
    {
      # The daily Open LLM brief cron job (moved from amy's microVM) scans
      # its blog feeds with blogwatcher-cli; the feed db sits in the
      # account home.
      dave-hermes.packages = [ (pkgs.callPackage ../../pkgs/blogwatcher-cli { }) ];
    }
  ];

  # Every agent's home on its own datasets (../../modules/nixos/entity-storage),
  # with the defaults unless ./configuration.nix gives it a quota. A new
  # agent gets them on the switch that creates its account, before
  # anything writes its home (the module's header says how); its units
  # also order after the reconciler, so they never fill a home that is
  # not mounted yet.
  hyper.entityStorage.users = lib.mapAttrs (_: _: { }) config.services.hyperhermes.agents;
  systemd.services = lib.mkMerge (
    lib.mapAttrsToList (
      name: _:
      # The units running in the home (camofox keeps to the state dir).
      lib.genAttrs [ "hermes-agent-${name}" "hermes-dashboard-${name}" ] (_: {
        after = [ "entity-storage.service" ];
        wants = [ "entity-storage.service" ];
        # Never fill a home whose dataset is missing (a refused reconcile
        # would then need a migration): fail to start instead.
        unitConfig.AssertPathIsMountPoint = config.users.users.${name}.home;
      })
    ) config.services.hyperhermes.agents
  );

  # What is easy to forget when adding an agent and can be checked here.
  # (A missing dashboards account, slot id or uid fails on its own.)
  assertions =
    let
      agents = config.services.hyperhermes.agents;
      denied = config.hyper.vaultIds.deniedUsers;
      # Agents without vault-ro: `vault = false` in the data file, or not
      # in it at all.
      offVault = lib.filterAttrs (name: _: !(vaultReaders ? ${name})) agents;
      undenied = lib.filter (name: denied.${name} or null != offVault.${name}.uid) (
        lib.attrNames offVault
      );
      deniedReaders = lib.filter (name: denied ? ${name}) (lib.attrNames vaultReaders);
      slotless = lib.filter (name: !agents.${name}.slot.enable) (lib.attrNames agents);
    in
    [
      {
        assertion = undenied == [ ];
        message = ''
          machines/som: hermes agents without vault access need a deny ACL on
          bam's /vault: add them with their uid to hyper.vaultIds.deniedUsers
          (modules/nixos/vault-ids.nix) and run its setfacl on bam: ${
            lib.concatMapStringsSep ", " (n: "${n} (uid ${toString offVault.${n}.uid})") undenied
          }'';
      }
      {
        assertion = deniedReaders == [ ];
        message = "machines/som: vault-ro agents listed in hyper.vaultIds.deniedUsers: ${toString deniedReaders}";
      }
      {
        assertion = slotless == [ ];
        message = "machines/som: hermes agents without a slot (services.hyperhermes.agents in ./configuration.nix): ${toString slotless}";
      }
    ];

  # Every agent's dashboard and published ports, signed in through the
  # clan's pocket-id: the inventory declares the clients sso.oidcClients
  # lists (from the same ./hermes-dashboards.nix; the serve ports' client
  # with one callback pattern per agent), and their secrets come from
  # there. The exposure (domain, DNS, ACME) is in ./configuration.nix.
  services.hyperhermes.sso = {
    enable = true;
    inherit (config.hyper.oidc) issuer;
    accounts = lib.mapAttrs (name: _: name) data // dashboards.accounts;
    frontDoor.host = dashboards.frontDoor;
    clients = lib.mapAttrs (id: _: {
      secretFile = toString config.hyper.oidc.clients.${id}.secretFile;
    }) config.services.hyperhermes.sso.oidcClients;
  };
  services.hyperhermes.dashboards.enable = true;
  # Dave's builds of the two phone apps (hyperhermes/pkgs/android-apps),
  # signed with the clan's key, public at https://<front door>/apps/.
  services.hyperhermes.androidApps = {
    enable = true;
    host = dashboards.frontDoor;
    apps = {
      inherit (inputs.hyperhermes.packages.${pkgs.stdenv.hostPlatform.system}) hermes-mobile hermes-relay;
    };
  };
  services.hyperhermes.publish = {
    enable = true;
    # The serve ports before hyperhermes' 100-port window (30000 + (uid -
    # 1000) * 10: 5 private, 5 public): apps and links on som's agents
    # still use them.
    extraPortWindows = [
      {
        base = 30000;
        portsPerKind = 5;
      }
    ];
  };
  # Reload, not restart, on a config change: a restart drops every open
  # dashboard Chat websocket and serve-port connection mid-session.
  services.nginx.enableReload = true;

  # ssh.nix sets ControlPath ~/.ssh/control/%C fleet-wide; without the
  # directory every ssh fails. hermes runs with HOME = the account home, so
  # the login home is the only one.
  systemd.tmpfiles.rules = lib.concatLists (
    lib.mapAttrsToList (
      name: _:
      let
        home = config.users.users.${name}.home;
      in
      [
        "d ${home}/.ssh 0700 ${name} users -"
        "d ${home}/.ssh/control 0700 ${name} users -"
      ]
    ) data
  );

  # GPU jobs on vit, each agent as its own user with its own key.
  services.hyperhermes.sshKeyHosts = [ gpuHost ];
  # Every harness, not only hermes: spaces links it into each user's
  # skill roots (pi, omp, claude-code); hermes agents read it as a root
  # (the agents above).
  spaces.agentHarnesses.skills = [
    gpuSkill
    storageSkill
  ];
  # The storage skill for every agent.
  services.hyperhermes.skillDirs = [ "${storageSkill}/share/skills" ];

  # The agents' private /tmp, as in their own sessions
  # (../../modules/nixos/per-user-tmp).
  services.hyperhermes.perUserTmp = config.hyper.perUserTmp.enable;

  # som holds keys that are root on the whole fleet, and the agents are
  # untrusted (prompt-injectable): no namespaces, setuid or io_uring for
  # them and their tools (the option's description lists what that costs).
  services.hyperhermes.hardening.enable = true;

  # Speech-to-text for every agent's voice notes: one Whisper
  # large-v3-turbo (int8, 8 threads x 2 at once) instead of each gateway's
  # own `base`; ~0.3-0.5x real time on the 9950X under load, ~2 GB.
  # som's Radeon 610M (2 CUs) loses to the CPU (whisper.cpp Vulkan: 20 s
  # vs 10 s for 51 s of speech), so no GPU here.
  services.hyperhermes.stt.enable = true;

  services.hyperhermes.browser = {
    enable = true;
    # browser_solve_captcha's model: CaptchaKraken on vit
    # (../../modules/nixos/captchakraken-server.nix, which admits som's
    # yggdrasil address). The agents' uids leave through Mullvad, whose kill
    # switch passes yggdrasil (200::/7).
    captchaSolver.baseUrl = "http://vit.d:8096/v1";
    # read_file's scanned-PDF OCR and the agents' `ocr` CLI: Typhoon OCR on
    # vit (../../modules/nixos/ocr-server), same yggdrasil path and
    # admission as the captcha model.
    ocr.baseUrl = "http://vit.d:8098";
    # web_search's SearXNG at upstream master (flake input `searxng`):
    # nixpkgs' snapshot lags weeks behind the engine fixes.
    searxng.source = inputs.searxng;
    # All agents' browsers together (each up to 2.5 GB with its subagents'
    # contexts): at most 24 GB of som's 60.
    limits.totalMemoryMaxMB = 24576;
  };
  # searx through the tunnel (./configuration.nix) reaches, off it, only
  # its own listener 127.0.0.1:8890 (replies to the agents) and the
  # tunnel's DNS on 127.0.0.153:53: no other loopback service, no LAN
  # (mullvad-egress's tunnelOnly: cgroup filter + nftables by uid).
  hyper.mullvadEgress.tunnelOnly.searx =
    lib.mkIf (lib.elem "searx" config.hyper.mullvadEgress.users)
      [
        "127.0.0.1:${toString config.services.searx.settings.server.port}"
      ];
  # web_search's 10-min canary and the nightly bump's sandboxed scratch
  # SearXNG (its own Mullvad user, like searx).
  hyper.searxngCanary.candidate.enable = true;
  # spaces' microVM module and its slirp-facing SearXNG stay off: spaces
  # would otherwise give every normal user (dave, agent, hsjobeki,
  # nixremote, ...) a hermes microVM, and the browser module runs its own
  # loopback SearXNG.
  services.hermes-microvm.enable = false;
  services.spaces-searxng.enable = false;

  # Agents with `lan = false` (./hermes-agents-data.nix) reach no LAN at
  # all (../../modules/nixos/zt-eu-lan-guard, imported by
  # ./configuration.nix): no private/ULA/link-local/multicast range, no home
  # LAN /64 or router WAN link (other slots, bam, the routers), no
  # yggdrasil (every fleet machine's open ports). What they
  # need stays: som's own addresses (TeamClaude, the dashboards, the
  # wallet, loopback services; /vault is som's NFS mount over wg-vault,
  # opened by the kernel, not their sockets), vit over yggdrasil on ssh
  # (gpu-host skill), CaptchaKraken and OCR only (vit applies the same
  # guard to their accounts there, ../../modules/nixos/hermes-agents-gpu-host.nix),
  # the internet through Mullvad, their own slot, and p0's inference API.
  hyper.ztEuLanGuard.noLan =
    let
      noLan = lib.attrNames (lib.filterAttrs (_: a: !(a.lan or true)) data);
      slotOf = name: config.services.hyperhermes.agents.${name}.slot.id;
      vitYgg = inputs.clan-core.clanLib.getPublicValue {
        flake = config.clan.core.settings.directory;
        machine = "vit";
        generator = "yggdrasil";
        file = "address";
      };
    in
    {
      users = noLan;
      prefixes = [ "${config.services.container-slots.ipv6Prefix}::/64" ];
      allow = lib.genAttrs noLan (name: [
        { address = "10.43.${toString (slotOf name)}.2"; }
        {
          address = "${config.services.container-slots.ipv6Prefix}::5107:${lib.toLower (lib.toHexString (slotOf name))}";
        }
        # inference.p0.contact (../../modules/nixos/virtualisation.nix).
        {
          address = "2405:9800:b901:94e3::feed:da7a";
          ports = [ 443 ];
        }
        # vit.d: ssh (GPU jobs, only with an account there), captchaSolver
        # and ocr (browser above).
        {
          address = vitYgg;
          ports = lib.optional (gpuUsers ? ${name}) 22 ++ [
            8096
            8098
          ];
        }
      ]);
    };

  # Host-wide (merged into every agent's config.yaml): one shared session per
  # group chat. By default hermes keys a group session per sender, so
  # momentum's room members would talk to separate agents and a /model
  # override would bind only to the issuer's lane. Both flags must agree: the
  # adapter reads its own copy and the gateway drops routed events whose key
  # disagrees. The other agents are DM bots or dashboard/SSH only, so the
  # flags change nothing for them.
  services.hyperhermes.settings = {
    group_sessions_per_user = false;
    gateway.platforms.telegram.extra.group_sessions_per_user = false;
    # delegate_task runs at most this many subagents at once (hermes
    # tools/delegate_tool_config.py, default 10); background delegations
    # share the same cap.
    delegation = {
      max_concurrent_children = 20;
      # Each background task returns as soon as it finishes instead of one
      # message after the whole call (tools/delegate_tool_dispatch.py); the
      # model can still bundle tasks with a shared `group`.
      independent_completions = true;
    };
  };
}
