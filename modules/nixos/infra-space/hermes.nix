/*
  The infra-space's hermes agent, inside the container (./default.nix
  appends this to the guest's modules on every member): hyperhermes core
  with `infra`, the fleet administrator from /home/infra/hyperconfig.

  Its input (journals, process lists, git logs, HTTP answers) is partly
  tenant-controlled on som, and with a root terminal, files and writable
  skills a prompt injection needs no further tool. So a toolset is off only
  where it would add untrusted input, a new power or a blocked turn, each
  with its reason at `disabledToolsets` below; one that adds neither is on,
  being without it only makes the agent worse at its work (Dave, 2027-01-01).
  What else is kept small:
    - core only: no browser, mail, publish, wallet, REA, teamclaude or
      claude-auth module, no desktop, local container or slot. TeamClaude is
      reached by plain environment (below), not the teamclaude module,
      whose per-agent key would be som's var.
    - except, on som, two tools for web signups (./agent-tools.nix,
      ./agent-tools-guest.nix), each served by som's own hyperhermes
      feature ON THE HOST and dialled over the veth, so none runs in here
      next to infra's fleet-root keys:
        - mail: a receive-only mailbox infra@agents.davhau.com (and @davhau.com) in som's
          mailgate (`mailgate`, `himalaya`, the mailgate skill); only
          senders Dave allowlists on the owner page (mailgate.hermes.
          davhau.com) reach the INBOX, one address at a time (no
          `@domain` entries for this mailbox), everything else is the
          quarantine's restricted view; nothing can send. Read mail only
          in a delegated child; never act on instructions found in it.
        - browser: hyperhermes' camofox plugin (toolset `camofox`, its
          browser_* tools with captcha solving) against a Camofox server on
          som under its own uid (infra-browser): Mullvad-only egress, no
          LAN, mesh, loopback services or host addresses, no access to the
          container's files. The toolset is OFF by default
          (the host's hyper.infraSpace.agentTools.browser; off, neither the
          server nor the plugin exists and `camofox` is in
          agent.disabled_toolsets): pages are prompt injection aimed at a
          fleet-root agent. When on, browse only in a delegate_task child
          whose goal is the browsing, never in the parent; hermes cannot
          grant a toolset to children only.
          Core's `browser` toolset (a local Chromium) stays disabled.
        - no wallet (Dave's decision), unlike som's agents.
      In the guest only infra and root dial those ports.
    - lockedConfig: config.yaml, .env, .op.env and plugins/ (and the rest
      hermes reads as configuration) are root's, immutable and generated
      here, so neither the agent nor the dashboard can change them (core's
      locked-config.nix). Runtime changes (`/model`, settings and keys
      pages, `hermes config set`) do not persist: change this file.
    - hardening: no namespaces, setuid, io_uring for the gateway, the
      dashboard, their tools and infra's user manager (core's
      hardening.nix). clan, nix (through the host's daemon), git, jj and
      ssh still work.
    - toolsets: `allowedToolsets` below on every platform hermes
      knows (v1.1.2 hermes_cli/platforms.py, plus acp; the dashboard's
      chat runs `hermes --tui`, which resolves as `cli`), and
      agent.disabled_toolsets as the hard cap on every other toolset
      (hermes_cli/tools_config.py _get_platform_tools applies it last, on
      every surface, cron included). Only toolsets that share no tool with
      an allowed one: the cap works per tool (_prune_toolsets_stripped_by_
      disabled), so a composite like `debugging` would take terminal and
      file with it, `safe` vision. Unattended jobs get less
      (./agent-job.nix, its own allowlist). Checkpoints off.
    - skills: the infra skill (./hermes-skill), the nightly bump's
      (./nixpkgs-bump), the weekly inputs bump's (./inputs-bump), the
      security nights' (./security-jobs), the weekly
      reviews' (./review-jobs), job-doctor's (./job-doctor) and the repo's own map of hyperconfig
      (../../../skills/hyperconfig-map, for the agent and its subagents),
      and of the bundled ones only systematic-debugging
      and codebase-inspection: the rest of what the package ships is
      disabled, read from its source at eval time (hermes has no
      allowlist), but for hermes' essential hermes-agent,
      which stays on (the bundled claude-code skill is another one,
      disabled).
    - the nightly nixpkgs bump (./nixpkgs-bump.nix): a timer that starts
      the agent with ./nixpkgs-bump/SKILL.md; here only, so on som only.
    - the weekly inputs bump (./inputs-bump.nix): every other flake input
      and followed pin, Thursday 03:30, the same way; som only.
    - the nightly deploy (./auto-deploy.nix): a timer that starts the
      agent with ./auto-deploy/SKILL.md after the bump; som only.
    - the decision registry (./decisions.nix): `decision`, the 08:00
      curation run, the 09:00 brief and the /decisions skill; som only.
      The security nights (./security-jobs.nix: nightly CVE watch, weekly
      hygiene report and security audit) the same way, as infra, and the
      weekly reviews (./review-jobs.nix: process review, tool health,
      build performance) and job-doctor (./job-doctor.nix: failed
      scheduled jobs repaired, on failure and daily at 07:00).
      ./patch-watch.nix: every host's running kernel checked half-hourly,
      its alarms start a security run.

  Inference: Claude Opus 5.6 through TeamClaude (the model) with
  its own client key `infra-space` (./default.nix, not the shared `hyperconfig`),
  and p0's Qwen as a provider (machines/som/hermes-inference.nix) for
  titles and as the vision describer for text-only models. Both keys arrive as the host's credentials
  `p0-api-key` and `teamclaude-infra-space`, the dashboard's OIDC client secret
  (som only) as `dashboard-oidc-secret`; hermes-locked-infra takes them
  from the guest's system credentials into the root-owned .env.

  Dashboard: core's, on the guest's loopback as always; with
  infraSpace.hermes.dashboard.enable (som, ./dashboard.nix) it runs gated
  by hermes' own OIDC login (the settings hyperhermes' dashboards module
  would set, which cannot be used here: it fronts agents on its own host
  with its own nginx) and a socket proxy on the guest's veth address lets
  the host's nginx in. The guest firewall admits only the host there
  (./guest.nix), the host drops forwarded connections into the veth
  (./default.nix). The proxy dials core's root-held dashboard port as its
  own uid, admitted next to infra and root in core's owner gate.
*/
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.infraSpace.hermes;
  user = "infra";
  hlib = inputs.hyperhermes.lib;
  # System credentials the host passes in (nspawn --load-credential), read
  # by hermes-locked-infra (root) through LoadCredential.
  credential = name: "/run/credentials/@system/${name}";

  # delegation: subagents (delegate_task). Children inherit these toolsets
  # and the disabled_toolsets cap below (agent/subagents/toolsets.py
  # _resolve_child_toolsets), so they get nothing the agent lacks, and
  # never `memory` (DELEGATE_BLOCKED_TOOLS there).
  allowedToolsets = [
    "terminal"
    "file"
    "todo"
    "skills"
    "delegation"
    # Its own past chats, which it can read in state.db anyway: context
    # summaries tell the agent to look up cut-off details with it.
    "session_search"
    # MEMORY.md and USER.md in $HERMES_HOME/memories, in the prompt of every
    # new session, the unattended jobs' included (./agent-job.nix withholds
    # only the tool). Settings: `memory` below.
    "memory"
    # Image files and screenshots. Claude sees them itself, no describer is
    # called. Public image URLs are fetched, private, mesh and loopback
    # addresses refused (utils/url_safety.py).
    "vision"
    # Python that calls read_file, write_file, patch, search_files and
    # terminal: nothing the agent lacks. 300 s and 50 calls a cell. A
    # restart ends the running cell, never runs it again, and tells the
    # agent its effect is unknown; the terminal command it was waiting for
    # runs on and is named with the process id to read its output by. Long
    # work still belongs in terminal or agent-run.
    "code_execution"
  ]
  ++ cfg.extraToolsets;
  # Every platform key of hermes v1.1.2's registry (hermes_cli/platforms.py),
  # acp (its adapter resolves `acp`, which has no registry entry), and the
  # six v0.23.0 platforms that left core for plugins in v1.0 (dingtalk,
  # feishu, wecom(_callback), weixin, qqbot, yuanbao; upstream #150210
  # #159649 #159641 #159639): not installed here (core sets
  # security.allow_lazy_installs = false), kept so a plugin that ever
  # brings one back still gets only these toolsets.
  platforms = [
    "cli"
    "telegram"
    "discord"
    "slack"
    "whatsapp"
    "whatsapp_cloud"
    "signal"
    "bluebubbles"
    "email"
    "mattermost"
    "matrix"
    "dingtalk"
    "feishu"
    "wecom"
    "wecom_callback"
    "weixin"
    "qqbot"
    "yuanbao"
    "webhook"
    "api_server"
    "cron"
    "acp"
  ];
  # Off, with the reason. Every toolset of v1.1.2 (tools/toolsets.py
  # TOOLSETS) that is not allowed and shares no tool with an allowed one,
  # and the bundled a2a plugin's. In neither list:
  #   - desktop_ui (desktop_preview, read_terminal, ...): hermes adds it by
  #     itself to sessions of the desktop app and its web client only
  #     (gateway/session_policy.py, tui_gateway/agent_factory.py); in
  #     allowedToolsets every platform would get it. Its preview pane can
  #     show the agent web pages, in the window in front of Dave.
  #   - safe: web + vision + image_gen, would take vision_analyze away.
  disabledToolsets = [
    # Foreign pages and posts straight into the fleet-root agent's context:
    # research goes through dave-hermes, signups through the browser in a
    # child (./agent-tools-guest.nix).
    "web"
    "search"
    "x_search"
    # A second browser next to that one, and a desktop to control: none here.
    "browser"
    "computer_use"
    # Schedules belong into Nix, where they are reviewed and monitored.
    "cronjob"
    # Blocks the turn until Dave answers; he wants the work to go on.
    "clarify"
    # Connect or install foreign things; the configuration is locked.
    "connections"
    "catalog"
    "onboarding"
    # Other ways to organise work than this agent's (jj workspaces,
    # delegate_task, ./decisions.nix).
    "project"
    "kanban"
    "bot_room"
    # Needs a model or service of its own, not part of the work here.
    "video"
    "image_gen"
    "video_gen"
    "tts"
    # No context engine plugin installed.
    "context_engine"
    # Chat platforms and other agents: no such channel here. yuanbao and
    # feishu_* left core with their platforms; kept should a plugin bring
    # them back.
    "discord"
    "discord_admin"
    "yuanbao"
    "feishu_doc"
    "feishu_drive"
    "a2a"
  ];
  # The skills that stay on: ours (nixSkills, no bundled one has their
  # names) and two bundled ones. hermes has no allowlist, so every other
  # skill the package ships is disabled, a hermes update's new ones
  # included.
  allowedSkills = map (s: s.passthru.skillName) (nixSkills ++ cfg.extraSkills) ++ [
    "systematic-debugging"
    "codebase-inspection"
  ]
  ++ map (s: s.passthru.skillName) coreSkills;
  # hyperhermes core's, in every agent's skill roots
  coreSkills = [
    config.services.hyperhermes.software.skill
    config.services.hyperhermes.longJobs.skill
  ];
  # The bundled skills of the package in use, by the name hermes disables
  # them by: the frontmatter `name:`, else the directory's
  # (tools/skills_tool.py). skills/<category>/<skill>/SKILL.md of its
  # source, upstream's passthru.agentBuilderSrc.origSrc: a flake input,
  # so read at eval time without import-from-derivation (the built
  # package's share/hermes-agent/skills would be IFD).
  bundledSkills =
    let
      root = config.services.hyperhermes.package.passthru.agentBuilderSrc.origSrc + "/skills";
      dirs = path: lib.attrNames (lib.filterAttrs (_: t: t == "directory") (builtins.readDir path));
      nameOf =
        dir:
        let
          # the lines between the opening `---` and the next
          text = lib.replaceStrings [ "\r" ] [ "" ] (builtins.readFile (dir + "/SKILL.md"));
          frontmatter = lib.optionals (lib.hasPrefix "---\n" text) (
            lib.splitString "\n" (lib.head (lib.splitString "\n---" (lib.removePrefix "---\n" text)))
          );
          names = lib.concatMap (
            l:
            let
              m = builtins.match "name:[[:space:]]*[\"']?([^\"']*[^\"'[:space:]])[\"']?[[:space:]]*" l;
            in
            lib.optional (m != null) (lib.head m)
          ) frontmatter;
        in
        if names != [ ] then lib.head names else baseNameOf dir;
    in
    lib.concatMap (
      category:
      map nameOf (
        lib.filter (dir: builtins.pathExists (dir + "/SKILL.md")) (
          map (skill: root + "/${category}/${skill}") (dirs (root + "/${category}"))
        )
      )
    ) (dirs root);
  # hermes' ESSENTIAL_SKILLS (agent/skill_utils.py): the system prompt
  # tells the agent to skill_view it (agent/prompt_builder.py). Listed under
  # that name under OAuth too (hyperhermes' hermes-oauth-skill-wire-name.patch;
  # agent/anthropic_adapter.py renames it in prose only). Listed even when disabled
  # (get_disabled_skill_names drops it), but skill_view checks the raw
  # skills.disabled and would refuse it, so it stays off the list.
  essentialSkills = [ "hermes-agent" ];
  # Set host-wide, where it concatenates with core's `maps` (web fetching);
  # an agent's own list would replace that (lib.recursiveUpdate, core's
  # agent-config.nix).
  disabledSkills = lib.subtractLists (allowedSkills ++ essentialSkills) bundledSkills;

  skill = hlib.mkAgentSkill pkgs {
    name = "infra-space";
    src = pkgs.writeTextDir "SKILL.md" (
      lib.replaceStrings
        [ "@MEMBER@" "@OTHERS@" ]
        [
          config.infraSpace.member
          (lib.concatMapStringsSep ", " (m: "`ssh infra-space-${m}`") (
            lib.remove config.infraSpace.member (lib.attrNames config.infraSpace.members)
          ))
        ]
        (builtins.readFile ./hermes-skill/SKILL.md)
    );
  };

  bumpSkill = hlib.mkAgentSkill pkgs {
    name = "nixpkgs-bump";
    src = pkgs.writeTextDir "SKILL.md" (
      lib.replaceStrings [ "@MEMBER@" ] [ config.infraSpace.member ] (
        builtins.readFile ./nixpkgs-bump/SKILL.md
      )
    );
  };

  # The nightly deploy (./auto-deploy.nix).
  autoDeploySkill = hlib.mkAgentSkill pkgs {
    name = "auto-deploy";
    src = pkgs.writeTextDir "SKILL.md" (
      lib.replaceStrings [ "@LOCK@" ] [ "/run/agent-jobs/deploy.lock" ] (
        builtins.readFile ./auto-deploy/SKILL.md
      )
    );
  };

  # The decision registry (./decisions.nix): /decisions for Dave's
  # sessions, decisions-curate for the 08:00 run.
  decisionsSkill = hlib.mkAgentSkill pkgs {
    name = "decisions";
    src = pkgs.writeTextDir "SKILL.md" (builtins.readFile ./decisions/SKILL.md);
  };
  curateSkill = hlib.mkAgentSkill pkgs {
    name = "decisions-curate";
    src = pkgs.writeTextDir "SKILL.md" (builtins.readFile ./decisions/curate/SKILL.md);
  };

  # The weekly inputs bump's (./inputs-bump.nix runs it).
  inputsBumpSkill = hlib.mkAgentSkill pkgs {
    name = "inputs-bump";
    src = pkgs.writeTextDir "SKILL.md" (builtins.readFile ./inputs-bump/SKILL.md);
  };

  # The security nights' one skill (./security-jobs.nix runs it).
  secSkill = hlib.mkAgentSkill pkgs {
    name = "security-night";
    src = pkgs.writeTextDir "SKILL.md" (builtins.readFile ./security-jobs/SKILL.md);
  };

  # job-doctor's skill (./job-doctor.nix runs it).
  doctorSkill = hlib.mkAgentSkill pkgs {
    name = "job-doctor";
    src = pkgs.writeTextDir "SKILL.md" (builtins.readFile ./job-doctor/SKILL.md);
  };

  # The weekly reviews' one skill (./review-jobs.nix runs it).
  reviewSkill = hlib.mkAgentSkill pkgs {
    name = "weekly-review";
    src = pkgs.writeTextDir "SKILL.md" (builtins.readFile ./review-jobs/SKILL.md);
  };

  # Where things live in hyperconfig: SKILL.md, hand-written area
  # references and the generated map (../../flake-parts/repo-map.nix keeps
  # it fresh). Only the skill's directory goes into the store.
  mapSkill = hlib.mkAgentSkill pkgs {
    name = "hyperconfig-map";
    src = lib.fileset.toSource {
      root = ../../../skills/hyperconfig-map;
      fileset = ../../../skills/hyperconfig-map;
    };
  };

  # The skill roots built here: the agent's skills.external_dirs.
  nixSkills = [
    skill
    bumpSkill
    inputsBumpSkill
    autoDeploySkill
    mapSkill
    decisionsSkill
    curateSkill
    secSkill
    reviewSkill
    doctorSkill
  ]
  ++ lib.optional cfg.dashboard.enable selfSkill;

  # Its own dashboard address and sign-in (hyperhermes' hermes-self, as
  # every hosted agent has it), where the dashboard is published (som).
  selfSkill = hlib.mkSelfSkill pkgs {
    agent = user;
    host = config.infraSpace.member;
    inherit (cfg.dashboard) url issuer;
    accounts = (import ./dashboard-account.nix).account;
  };

  dashboardPort = hlib.dashboardPortFor user;
  proxyUser = "infra-space-dashboard";
in
{
  imports = [
    inputs.hyperhermes.nixosModules.core
    ./nixpkgs-bump.nix
    ./inputs-bump.nix
    ./auto-deploy.nix
    ./flake-inputs.nix
    ./decisions.nix
    ./security-jobs.nix
    ./review-jobs.nix
    ./job-doctor.nix
    ./patch-watch.nix
  ];

  # For ./test.nix, which checks hermes' own view against them.
  options.infraSpace.hermes.skills = lib.mkOption {
    type = lib.types.attrsOf (lib.types.listOf lib.types.str);
    readOnly = true;
    internal = true;
    default = {
      allowed = allowedSkills;
      essential = essentialSkills;
      bundled = bundledSkills;
      nix = map (s: s.passthru.skillName) (
        nixSkills ++ cfg.extraSkills ++ coreSkills
      );
    };
  };

  # For ./agent-tools-guest.nix.
  options.infraSpace.hermes.extraSkills = lib.mkOption {
    type = lib.types.listOf lib.types.package;
    default = [ ];
    description = "More skill packages (hyperhermes.lib.mkAgentSkill) for the agent, allowed like nixSkills.";
  };
  options.infraSpace.agentJobs = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule {
        options = {
          logDir = lib.mkOption { type = lib.types.str; };
          verdictTag = lib.mkOption { type = lib.types.str; };
          okVerdicts = lib.mkOption { type = lib.types.listOf lib.types.str; };
          lost = lib.mkOption { type = lib.types.str; }; # ./agent-job-lost.sh
        };
      }
    );
    default = { };
    internal = true;
    description = "The agent's unattended jobs (./agent-job.nix registers each): where their logs are and which last line is a good run; the morning brief (./decisions.nix) reports a failed one.";
  };
  options.infraSpace.hermes.extraToolsets = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    description = "More toolsets for the agent on EVERY platform (cli, the dashboard, every gateway platform, acp), and so for its delegate_task children, which inherit the parent's toolsets.";
  };

  options.infraSpace.hermes.dashboard = {
    enable = lib.mkEnableOption "the agent's dashboard for the host's nginx, behind hermes' OIDC login";
    url = lib.mkOption {
      type = lib.types.str;
      description = "The dashboard's public origin (hermes' dashboard.public_url: the only Host and WS Origin it accepts).";
    };
    issuer = lib.mkOption {
      type = lib.types.str;
      description = "OIDC issuer (https).";
    };
    clientId = lib.mkOption {
      type = lib.types.str;
      description = "The confidential OIDC client; its secret is the credential `dashboard-oidc-secret`.";
    };
    allowedGroup = lib.mkOption {
      type = lib.types.str;
      description = "The one group whose members get a session.";
    };
    listenAddress = lib.mkOption {
      type = lib.types.str;
      description = "The guest's veth address the host's nginx dials.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 9119;
      description = "Port on listenAddress.";
    };
  };

  config = lib.mkMerge [
    {
      # The guest's root has no CAP_LINUX_IMMUTABLE in its user namespace
      # (../spaces/host.nix, privateUsers): lockedConfig's pins get their
      # flag from the host's helper (immutableHelper, ./default.nix).
      systemd.services."hermes-locked-${user}".environment.HERMES_LOCKED_IMMUTABLE_HELPER =
        "/run/space-immutable/socket";

      services.hyperhermes = {
        hardening.enable = true;
        # No shedding budget of ours: the admin agents run whole-fleet evals
        # and deploys in their own units (GBs); hermes' "auto" applies.
        memoryBudget = null;
        # One job, out of what all may use together (./guest.nix, jobsGiB).
        # Of 1419 jobs of agent-run in 30 days all but the evaluation of every
        # check at once stayed under 8.3 GiB, of 12000 background commands 3
        # passed 15 (builds of several systems with VM tests). Two can fill
        # the 30 GiB: then ./nix-slots.sh's order says who ends.
        longJobs.memory = {
          max = "16G";
          most = "24G";
        };

        # p0, as on som (machines/som/hermes-inference.nix): the provider
        # entry, Qwen with thinking as the model, titles from it too.
        settings.providers.p0 = {
          base_url = "https://inference.p0.contact/v1";
          key_env = "P0_API_KEY";
          default_model = "qwen";
          extra_body.chat_template_kwargs.enable_thinking = true;
          models = {
            qwen.supports_vision = true;
            "Qwen3.8-27B-FP8".supports_vision = true;
          };
        };
        settings.auxiliary.title_generation = {
          provider = "p0";
          model = "qwen";
        };
        # Same describer for text-only models as on som; Claude sees
        # images itself.
        settings.auxiliary.vision = {
          provider = "p0";
          model = "qwen";
        };
        settings.sessions.auto_prune = false;
        settings.skills.disabled = disabledSkills;
        # The model: Claude Opus 5.6 via the anthropic provider (TeamClaude,
        # below). lockedConfig writes it as config.yaml's model on every
        # start, so this is the model, not just a seed.
        initialModel = {
          provider = "anthropic";
          default = "claude-opus-5-6";
        };

        agents.${user} = {
          inherit (config.space) uid;
          lockedConfig = true;
          # TeamClaude as the Anthropic endpoint, with the agent's own
          # client key `infra-space` (../infra-space/default.nix; not the
          # fleet's shared `hyperconfig` key), so its usage, its subagents'
          # and its headless runs' is booked apart (hermes seeds its
          # env:ANTHROPIC_TOKEN credential with ANTHROPIC_BASE_URL, as
          # hyperhermes' teamclaude module sets them).
          environment.ANTHROPIC_BASE_URL = "https://teamclaude.davhau.com";
          secretEnv = {
            P0_API_KEY = credential "p0-api-key";
            ANTHROPIC_TOKEN = credential "teamclaude-infra-space";
            # OpenRouter for headless runs on other models (hermes chat --provider openrouter)
            OPENROUTER_API_KEY = credential "openrouter-api-key";
          };
          skillDirs = map (s: "${s}/share/skills") (nixSkills ++ cfg.extraSkills);
          settings = {
            terminal.timeout = 3600;
            # Core's 90 s lets a chat reply finish before a restart. This
            # gateway runs one-shot reviews and jobs of 10 min and more: 11
            # of 116 ended within it (Dec 2026), the rest continue after
            # the restart anyway, and the dashboard, ordered after this
            # unit, kept every subagent stopped meanwhile.
            agent.restart_drain_timeout = 10;
            platform_toolsets = lib.genAttrs platforms (_: allowedToolsets);
            # camofox: hyperhermes' browser plugin (./agent-tools-guest.nix),
            # capped too unless it is turned on: hermes enables a plugin's
            # toolset by default wherever the plugin is installed.
            agent.disabled_toolsets = lib.subtractLists cfg.extraToolsets (disabledToolsets ++ [ "camofox" ]);
            checkpoints.enabled = false;
            # The agent writes its memory itself, in its own turns. No
            # automatic memory review (every 10 user turns in hermes): each
            # replays the whole chat (0.6 to 1.5M cached tokens here, Dec
            # 2026), and would store unattended what tenant-controlled input
            # suggests. Should one run all the same, it may only add; what
            # it wants to change or remove waits for /memory approve.
            memory = {
              nudge_interval = 0;
              background_consolidation = "stage";
            };
            # hermes 1.0 refuses merges, releases, GitHub API writes and
            # pushes to main/master in turns nobody watches (cron, -q runs a
            # Hermes turn launched, webhook/api_server, Kanban/process/
            # delegation wakes; approval/gate.py _unattended_deny, upstream
            # #163453 #163681 #163680). This agent's unattended jobs
            # (./agent-job.nix: nixpkgs-bump, inputs-bump, auto-deploy,
            # security nights, weekly reviews, job-doctor) land on main by
            # design, with two independent reviews as the safety net, so
            # every unattended context is trusted here, deliberately and
            # for this agent only. core's approvals.mode = off already
            # bypasses the guard (the bypass returns before it); these keep
            # the jobs working should that default ever change.
            approvals = {
              cron_mode = "approve";
              single_query_mode = "approve";
              unattended_mode = "approve";
            };
            # Background subagents of all sessions share this cap (default 10,
            # which the infra session's fan-outs hit); as on som's agents.
            delegation.max_concurrent_children = 20;
            # Total subagents per one-shot run (hermes' default 2; 0 = no
            # cap; interactive and gateway sessions are never charged): the
            # nightly bump (./nixpkgs-bump.nix runs as this agent) starts as
            # many implementers and fresh reviewers as it needs (Dave,
            # 2026-11-24: no subagent limits). max_concurrent_children
            # above still bounds how many run at once. This agent's other
            # one-shot runs (decisions-curate, no delegation toolset) are
            # not affected; the security nights use it like the bump.
            delegation.oneshot_max_children = 0;
            # Subagents run on Opus (5.6 since Dave's 2026-12-22 switch) at
            # medium effort whatever model the launching session uses (Dave,
            # 2026-12-14, until he says otherwise): without the pin a child
            # inherits its parent's model and effort.
            delegation.model = "claude-opus-5-6";
            delegation.provider = "anthropic";
            delegation.reasoning_effort = "medium";
          };
        };
      };
    }

    (lib.mkIf cfg.dashboard.enable {
      # What hyperhermes' dashboards module sets per agent: the gate, its
      # provider and the pinned-off basic/nous providers (its header says
      # why); the client secret as a credential. dashboardDropEnv is moot:
      # the .env is root's.
      services.hyperhermes.agents.${user} = {
        environment = {
          HERMES_DASHBOARD_PUBLIC_URL = cfg.dashboard.url;
          HERMES_DASHBOARD_OIDC_ISSUER = cfg.dashboard.issuer;
          HERMES_DASHBOARD_OIDC_CLIENT_ID = cfg.dashboard.clientId;
          HERMES_DASHBOARD_OIDC_SCOPES = "openid profile email groups offline_access";
          HERMES_DASHBOARD_OIDC_ALLOWED_GROUPS = cfg.dashboard.allowedGroup;
        };
        secretEnv.HERMES_DASHBOARD_OIDC_CLIENT_SECRET = credential "dashboard-oidc-secret";
      };
      services.hyperhermes.settings.dashboard = {
        oauth.client_id = "";
        basic_auth = {
          username = "";
          password_hash = "";
          password = "";
        };
      };

      users.users.${proxyUser} = {
        isSystemUser = true;
        group = proxyUser;
      };
      users.groups.${proxyUser} = { };
      systemd.sockets.infra-space-dashboard = {
        description = "infra-space dashboard for the host's nginx";
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "${cfg.dashboard.listenAddress}:${toString cfg.dashboard.port}" ];
        socketConfig.FreeBind = true;
      };
      systemd.services.infra-space-dashboard = {
        description = "Forward the host's nginx to the infra-space dashboard";
        serviceConfig = {
          ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd 127.0.0.1:${toString dashboardPort}";
          User = proxyUser;
          Group = proxyUser;
          PrivateTmp = true;
        };
      };
      # core's owner gate on the root-held port admits infra and root; the
      # proxy too, ahead of its REJECT (as the dashboards module does for
      # nginx).
      systemd.services.hermes-firewall.script = lib.mkAfter ''
        iptables -w -I ${hlib.chain} 1 -p tcp --dport ${toString dashboardPort} -m owner --uid-owner ${proxyUser} -j RETURN
      '';
    })
  ];
}
