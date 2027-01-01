# som's hermes agents on hyperhermes (services.hyperhermes, the ./hyperhermes
# flake): one login account per agent, the gateway and dashboard natively
# as that account, state under /var/lib/hermes/<agent>/state. Entries here
# carry what differs per agent; the uids and each agent's profile
# (trusted, guest, untrusted: TeamClaude, OpenRouter, mail, wallet, REA,
# vault, GPU account on vit, LAN, slot, publish) are in
# ./hermes-agents-data.nix, whose table says what each profile gives and
# which agents differ; vit's GPU host reads it too.
# Who signs in to which agent's dashboard, and the front door:
# ./hermes-dashboards.nix. The brain:
# ./hermes-inference.nix.
#
# Site shape on top of hyperhermes, per agent:
#   - reader on /vault/parquet (`vault-ro`, ../../modules/nixos/vault-ids.nix)
#     with `vault`,
#   - its own ssh key (clan var hermes-agent-ssh-<agent>,
#     hyperhermes.nixosModules.clan) for vit, the GPU host, where it has an
#     account of the same uid with `gpu`
#     (../../modules/nixos/hermes-agents-gpu-host.nix) and which the
#     gpu-host skill teaches,
#   - the web dashboard at https://<agent>.<domain>/ (hyperhermes'
#     dashboards, behind the clan's pocket-id: hyper.oidc) and, with
#     `publish`, 10 published loopback ports at
#     https://<port>.<agent>.<domain>/ (hyperhermes' publish),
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
  data = import ./hermes-agents-data.nix;
  with' = flag: lib.filterAttrs (_: a: a.${flag}) data;
  # Agents in vault-ro.
  vaultReaders = with' "vault";
  # Agents with an account on vit.
  gpuUsers = with' "gpu";
  # Agents seeded with Claude Opus 5.6 through TeamClaude (the mkMerge
  # below): every TeamClaude agent but voice (spoken replies) and b3x
  # (Codex).
  opusAgents = lib.attrNames (
    removeAttrs (with' "teamclaude") [
      "voice"
      "b3x"
    ]
  );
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
    # No adb server logs in to a paired phone by itself.
    ../../modules/nixos/adb-auto-connect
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

  # One shared phoenixd Lightning wallet for the agents with `wallet`.
  services.hyperhermes.wallet.enable = true;

  services.hyperhermes.agents = lib.mkMerge [
    # The profile's flags (./hermes-agents-data.nix).
    (lib.mapAttrs (_: a: {
      inherit (a) uid openrouter;
      teamclaude.enable = a.teamclaude;
      mail.enable = a.mail;
      wallet.enable = a.wallet;
      rea.enable = a.rea;
      publish.enable = a.publish;
    }) data)
    # The gpu-host skill: the agents with an account on vit.
    (lib.mapAttrs (_: _: { skillDirs = [ "${gpuSkill}/share/skills" ]; }) gpuUsers)
    # Transcript-shedding budgets (MiB) above hyperhermes' default 768
    # (memoryBudget), kept from the former gateway MemoryHigh values: the
    # journal's "memory peak" of 2026-11-23..12-03 x 1.25. The units have
    # no MemoryHigh any more (container-slots.nix header).
    (lib.mapAttrs (_: mib: { memoryBudget = mib; }) {
      wolfgang = 4096; # peak 7.8 GB
      pinpox = 4096; # 3.3 GB
      dave-hermes = 2304; # 1.7 GB, seven profiles
      domi = 1792; # 1.3 GB
      stefan = 1536; # 1.2 GB
      davhau-bot = 1280; # 0.9 GB
    })
    # Claude Opus 5.6 through TeamClaude, thinking at medium, as the
    # seed-once default (opusAgents). initialModel seeds only a config
    # without a model (it replaces p0's Qwen seed, ./hermes-inference.nix);
    # configs still on the previous seed, Opus 5.5, move to 5.6 once at
    # the next start (`supersedes`), a model picked by hand stays.
    (lib.genAttrs opusAgents (_: {
      initialModel = {
        provider = "anthropic";
        default = "claude-opus-5-6";
        supersedes = [ "claude-opus-5-5" ];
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
      };

      adam = {
        description = "adam - hermes agent, read-only vault consumer";
        # adam's own Conduit push plugin (installed by him in his home's
        # plugins/), enabled on his request (2026-12-14) for the phone app
        settings.plugins.enabled = [ "conduit_push" ];
        sshKeys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICwDM+8310VQgkMpUu1Oz+ihDBBfCZ/akKMmUIPLgevR adambartnik@Adams-MacBook-Pro-2"
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPNDA04oPyLd5jYK5FYYYYDYwC9vlvToqgcEIusyI/Fb MacBook-Air"
        ];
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
        # Photos of the living-room TV through vit's webcam (dave-hermes only).
        skillDirs = [ "${tvCameraSkill}/share/skills" ];
        extraPackages = [
          pkgs.android-tools # adb to the TV
          pkgs.libmtp
        ];
      };

      # joe: dave's former amy microVM agent (hermes-grmpf), its state and
      # workspace copied over when amy's microVM was retired. Its own
      # account; dave signs in to its dashboard.
      joe = {
        description = "joe - dave's hermes agent (ex amy microVM)";
        sshKeys = adminKeys;
      };

      # thaigersprint: logs in with the admin keys, dave signs in to its
      # dashboard and dials it from hermes-desktop.
      thaigersprint = {
        description = "thaigersprint - hermes agent, no vault access";
        sshKeys = adminKeys;
        # Element (Matrix) gets the final reply only (Dave, 2026-12-29).
        settings = {
          matrix.gateway_restart_notification = false;
          display = {
            # These two exist only per agent, not per platform.
            memory_notifications = "off";
            background_process_notifications = "off";
            platforms.matrix = {
              tool_progress = "off";
              streaming = false;
              interim_assistant_messages = false;
              thinking_progress = false;
              show_reasoning = false;
              long_running_notifications = false;
              busy_ack_detail = false;
              busy_steer_ack_enabled = false;
              suppress_warning_notifications = true;
            };
          };
        };
      };

      # fpv: Project FPV, shared by dave and adam. Both own it
      # (./hermes-dashboards.nix lists both accounts): each signs in to its
      # dashboard and serve ports with his own pocket-id account, and either
      # confirms its mail allowlist requests; ssh with dave's admin keys and
      # adam's key.
      fpv = {
        description = "fpv - Project FPV, dave's and adam's shared agent";
        sshKeys = adminKeys ++ config.services.hyperhermes.agents.adam.sshKeys;
        # One subagent at a time (Dave, 2026-12-03): fpv fanned out up to
        # 18 headless Chromiums (its CI checks each start one) and pushed
        # som into OOM twice that day.
        settings.delegation.max_concurrent_children = 1;
      };

      # roman: Roman's agent for his two Home Assistant instances (MCP:
      # ./roman-home-assistant.nix). No keys of Roman's known yet, so no
      # ssh login; he signs in to its dashboard.
      roman = {
        description = "roman - hermes agent, Home Assistant";
        sshKeys = [ ];
      };

      daniel = {
        description = "daniel - hermes agent, read-only vault consumer";
        sshKeys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIO5mN7psSjBGRYcbYtxEt0UHp+1OuyyqPxtKa2vI8kf3 davhau-hermes"
        ];
      };

      # janine: logs in with Daniel's key (the `daniel` entry's,
      # referenced, not copied); she uses the dashboard.
      janine = {
        description = "janine - hermes agent, read-only vault consumer";
        sshKeys = config.services.hyperhermes.agents.daniel.sshKeys;
      };

      # wolfgang, anke, amunsen: no ssh keys, each uses the dashboard.
      wolfgang = {
        description = "wolfgang - Wolfgang's hermes agent, no vault access";
        # None: Wolfgang uses the dashboard.
        sshKeys = [ ];
      };
      anke = {
        description = "anke - Anke's hermes agent, no vault access";
        # None: Anke uses the dashboard.
        sshKeys = [ ];
      };
      amunsen = {
        description = "amunsen - Amunsen's hermes agent, no vault access";
        # None: Amunsen uses the dashboard.
        sshKeys = [ ];
      };

      # wiwo: no ssh keys, Wiwo uses the dashboard.
      wiwo = {
        description = "wiwo - Wiwo's hermes agent, read-only vault consumer";
        # None: Wiwo uses the dashboard.
        sshKeys = [ ];
      };

      # davhau-bot: Dave's bot on the geninf Zulip with Gitea access on
      # git.geninf.io (./davhau-bot.nix). ssh with Dave's admin keys. Web search,
      # extract and the Camofox browser stay (hyperhermes' per-agent
      # browser.enable would drop all web tools, not only the browser).
      davhau-bot = {
        description = "davhau-bot - Dave's Zulip bot on zulip.geninf.io with Gitea access on git.geninf.io";
        sshKeys = adminKeys;
      };

      # daniel-meli: a second agent of Daniel's; its owner connects a model
      # provider himself.
      daniel-meli = {
        description = "daniel-meli - hermes agent, no vault access";
        sshKeys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIO5mN7psSjBGRYcbYtxEt0UHp+1OuyyqPxtKa2vI8kf3 davhau-hermes"
        ];
      };

      # voice: the Voice PE's untrusted agent (../../modules/nixos/voice-gateway
      # routes Home Assistant's Assist turns and Sophon's ask_hermes to its
      # api_server). Home
      # Assistant through HA's MCP server as the non-admin HA user
      # voice-agent (its one LAN destination, voice-gateway); no ssh login
      # or fleet access. p0's Qwen as its model (seeded by
      # ./hermes-inference.nix), thinking off; Claude through TeamClaude
      # selectable (/model).
      voice = {
        description = "voice - Voice PE agent (untrusted), Home Assistant";
        # Spoken replies, so little thinking: reasoning_effort low (set in
        # ../../modules/nixos/voice-gateway/voice-agent.json; the gateway
        # also sends it per request) with Qwen's thinking capped at 128
        # tokens. tools/voice-bench (2026-12-14, 103 cases x3): thinking
        # off was ~0.1 s faster per turn but missed must-never-fail cases
        # (TV off -> open an app; an offer to cool not phrased as a
        # question), low kept them all, full thinking was ~0.4 s slower.
        settings.providers.p0.extra_body = {
          chat_template_kwargs.enable_thinking = true;
          thinking_token_budget = 128;
        };
        # A full hermes behind the voice (memory, cron to Dave's phone, web,
        # a sandboxed terminal and files, skills read-only; skills and memory
        # curated nightly on Claude Opus): the voice gateway sets its tools,
        # guards and prompt (../../modules/nixos/voice-gateway/voice-agent.json,
        # voice_agent.py, policy.py), gated by tools/voice-bench.
        # No ssh keys: dave reaches it only through its dashboard, in the
        # isolated "Hermes (voice)" app (../../modules/nixos/dave-desktop/isolated-apps.nix).
      };

      # momentum: a Telegram bot in ONE group chat where
      # several allow-listed people prompt it (connected on its dashboard).
      # Identity (uid 1100, vault-ro) in ../../modules/nixos/vault-ids.nix;
      # logs in with the admin keys until the consumer has one of their own.
      momentum = {
        sshKeys = adminKeys;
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
      # phoenixd's uid as allocated on som, pinned so the agents' local-port
      # allowlist (hyper.ztEuLanGuard.noLan below) can name the wallet's
      # owner.
      phoenixd.uid = 983;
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
      # Agents without vault-ro.
      offVault = lib.filterAttrs (name: _: !(vaultReaders ? ${name})) agents;
      undenied = lib.filter (name: denied.${name} or null != offVault.${name}.uid) (
        lib.attrNames offVault
      );
      deniedReaders = lib.filter (name: denied ? ${name}) (lib.attrNames vaultReaders);
      # The slot follows the data file's `slot` (./container-slots.nix).
      slotMismatch = lib.filter (name: agents.${name}.slot.enable != (data.${name}.slot or false)) (
        lib.attrNames agents
      );
      # Every agent is in the data file (its flags come from there).
      notInData = lib.attrNames (removeAttrs agents (lib.attrNames data));
    in
    [
      {
        assertion = undenied == [ ];
        message = ''
          machines/som: hermes agents without vault access need a deny ACL on
          bam's /vault: add them with their uid to hyper.vaultIds.deniedUsers
          (modules/nixos/vault-ids.nix; the clients apply it) and run its setfacl on bam: ${
            lib.concatMapStringsSep ", " (n: "${n} (uid ${toString offVault.${n}.uid})") undenied
          }'';
      }
      {
        assertion = deniedReaders == [ ];
        message = "machines/som: vault-ro agents listed in hyper.vaultIds.deniedUsers: ${toString deniedReaders}";
      }
      {
        assertion = slotMismatch == [ ];
        message = "machines/som: hermes agents whose slot.enable differs from their `slot` in ./hermes-agents-data.nix: ${toString slotMismatch}";
      }
      {
        assertion = notInData == [ ];
        message = "machines/som: hermes agents missing from ./hermes-agents-data.nix (uid and profile): ${toString notInData}";
      }
    ];

  # Every agent's dashboard and published ports, signed in through the
  # clan's pocket-id: the inventory declares the clients sso.oidcClients
  # lists (from the same ./hermes-dashboards.nix; the serve ports' client
  # with one callback pattern per agent), and their secrets come from
  # there. The exposure (domain, DNS, ACME) is in ./exposure.nix.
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
  # the released APKs' packages below, the newest of each app
  hyper.guestGcroots.hostRoots.android-apps = {
    paths = map (a: "android-apps/${a.pname}/*") (
      lib.filter (a: a ? versionCode) (lib.attrValues config.services.hyperhermes.androidApps.apps)
    );
    inUseWhile = "/var/lib/android-apps/index.html";
  };
  # Dave's builds of the phone apps (hyperhermes/pkgs/android-apps),
  # signed with the clan's key, public at https://<front door>/apps/.
  services.hyperhermes.androidApps = {
    enable = true;
    host = dashboards.frontDoor;
    apps = {
      inherit (inputs.hyperhermes.packages.${pkgs.stdenv.hostPlatform.system})
        hermes-mobile
        hermes-relay
        kyllene
        ;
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
  # An agent hears itself that one of its limits is 80 % used, here or on
  # the GPU host, and cleans up.
  services.hyperhermes.upkeep.storage = {
    "" = [
      "~"
      "~/scratch"
    ];
    ${gpuHost} = [
      "~"
      "~/jobs"
    ];
  };

  # The agents' private /tmp, as in their own sessions
  # (../../modules/nixos/per-user-tmp).
  services.hyperhermes.perUserTmp = config.hyper.perUserTmp.enable;

  # Every agent's dashboard (web dashboard, desktop apps' chat) runs on
  # demand: started by its first connection, exits after 30 idle minutes
  # (../../hyperhermes/modules/core/options.nix, dashboardIdleExit). Most
  # are unused most of the time, ~175 MB each.
  services.hyperhermes.dashboardIdleExit = 1800;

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
  # searx through the tunnel (./egress.nix) reaches, off it, only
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

  # Agents with `lan = false` (./hermes-agents-data.nix: every agent but
  # dave-hermes) reach no LAN at all (../../modules/nixos/zt-eu-lan-guard,
  # imported by ./egress.nix): no private/ULA/link-local/multicast
  # range, no home LAN /64 or router WAN link (other slots, bam, the
  # routers), no yggdrasil (every fleet machine's open ports). What they
  # need stays: som's own addresses as limited below (TeamClaude, the
  # dashboards, mail, the wallet, the loopback services; /vault is som's NFS mount over wg-vault,
  # opened by the kernel, not their sockets), vit over yggdrasil on ssh
  # (gpu-host skill, only with an account there), CaptchaKraken and OCR
  # (vit applies the same guard to their accounts there,
  # ../../modules/nixos/hermes-agents-gpu-host.nix), the internet through
  # Mullvad, their own slot, p0's inference API, the asof API
  # (../../modules/nixos/slot-api-clients) and the allows declared next to
  # their use (voice: ../../modules/nixos/voice-gateway; roman:
  # ./roman-home-assistant.nix, ./roman-esphome.nix; stefan's login:
  # ./stefan-pq.nix).
  #
  # Their sshd forwarding: only local TCP to som's loopback (Hermes
  # Desktop's SSH connection tunnels to the agent's `hermes serve` on
  # 127.0.0.1; adam's and willi's apps use it), which meets the same
  # local-port rules as their own connections.
  #
  # On som's own addresses (loopback included) they reach only their own
  # listeners, DNS, nginx (80/443: TeamClaude, the dashboards, published
  # ports, by name) and the loopback services hyperhermes hands each of
  # them (`localEndpoints`: its dashboard and Camofox ports, SearXNG, the
  # residential proxy, speech-to-text, mail's IMAP, the wallet, voice's
  # gateway MCP) and ollama, each answered only by its owner's uid. Not:
  # other accounts' servers (an ad hoc browser's CDP port, dev servers,
  # postgres), the slots' mesh ssh forwards, nginx's SNI port 444.
  hyper.ztEuLanGuard.noLan =
    let
      noLan = lib.attrNames (lib.filterAttrs (_: a: !a.lan) data);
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
      localPorts = [
        { port = 80; }
        { port = 443; }
      ]
      # ollama's API (agents call it directly, e.g. b3x); its pulls can't
      # reach the LAN (noLan.relayServices).
      ++ lib.optional config.services.ollama.enable {
        inherit (config.services.ollama) port;
        dynamicUser = config.services.ollama.user == null;
        owner = config.services.ollama.user;
      };
      localPortsFor = lib.genAttrs (lib.filter (n: config.services.hyperhermes.agents ? ${n}) noLan) (
        name: lib.attrValues config.services.hyperhermes.agents.${name}.localEndpoints
      );
      allow = lib.genAttrs noLan (
        name:
        # its own slot, if it has one
        lib.optionals data.${name}.slot [
          { address = "10.43.${toString (slotOf name)}.2"; }
          {
            address = "${config.services.container-slots.ipv6Prefix}::5107:${lib.toLower (lib.toHexString (slotOf name))}";
          }
        ]
        ++ [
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
        ]
      );
      sshLocalForwards = lib.genAttrs noLan (_: [
        "127.0.0.1:*"
        "localhost:*"
        "[::1]:*"
      ]);
    };

  # ollama's API has no auth: only Dave's account and the agents (b3x and
  # others call it directly) may dial it; not hsjobeki, nixremote or system
  # services (../../modules/nixos/ollama.nix).
  hyper.ollama.allowedUsers = [
    config.hyper.daveDesktop.user
  ]
  ++ lib.attrNames config.services.hyperhermes.agents;
  # Alloy's HTTP server (UI, /-/reload, support bundle; no auth): root only,
  # nothing on som calls it (../../modules/nixos/monitoring-client.nix).
  hyper.monitoringClient.uiUsers = [ ];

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
