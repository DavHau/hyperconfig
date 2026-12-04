# Zulip as an agent's chat front-end and as tools
# (`services.hyperhermes.agents.<name>.zulip`): the agent logs in as a
# Zulip bot, answers an allowlisted user's @-mention in a stream topic or a
# DM with exactly ONE message in that same topic or DM, and reads, searches
# and posts on Zulip through the `zulip` tools from any of its surfaces.
#
# The plugin is ../../pkgs/hermes-zulip-plugin (its header lists what it
# changes in the upstream adapter); per agent with zulip.enable this module
#   - links it into $HERMES_HOME/plugins/zulip of the home and of every
#     named profile (renewed before each start; profiles get the tools, the
#     platform runs in the agent's gateway) and enables it
#     (plugins.enabled is a union, ../core/agent-config.nix),
#   - hands it the bot's API key as secretEnv.ZULIP_API_KEY (a runtime file,
#     never in the store) and the rest as ZULIP_* in the agent's .env,
#   - adds the `zulip` skill (./skill/SKILL.md: tools, untrusted content,
#     allowlist rules, one reply, Zulip markdown, privacy),
#   - sets what makes Zulip get one final reply per request and nothing
#     else (hermes v0.23.0 keys, gateway/display_config.py and the files
#     named below). Per platform: no tool progress, streaming, interim or
#     thinking messages, reasoning, "still working" notices, busy acks or
#     warnings. Some keys are global in hermes, so they hold for this
#     agent's OTHER platforms too (Telegram, the dashboard's gateway
#     chats): display.busy_input_mode = queue (a second request waits for
#     its own turn and reply instead of interrupting or being steered into
#     the first; overrides the host's steer default), display.busy_ack_enabled
#     = false, display.memory_notifications and
#     display.background_process_notifications = off (each background
#     notice would start a turn with a reply of its own), and
#     agent.gateway_notify_interval = 0. zulip.gateway_restart_notification
#     = false keeps restart notices out of Zulip.
#   - sets ZULIP_HOME_CHANNEL (cron deliveries; hermes also posts a
#     "no home channel, use /sethome" notice into every new session while
#     none is set): homeChannel, else a DM with the first allowed user.
#
# Who may command the bot: allowedUsers (permanent) plus users an allowed
# user adds at runtime through the bot (persisted in the agent's state,
# $HERMES_HOME/zulip/allowlist.json; the tool acts only on a user
# @-mentioned in the allowed user's own request). Everyone else's messages
# are dropped before any work, and the gateway's authorization reads the
# same list, with unknown DMs ignored (no pairing codes). With
# strangerReply set, a stranger who @-mentions or DMs the bot gets that
# fixed text instead of silence (no LLM call; one per sender and
# conversation per hour, 20 per hour in all, persisted in
# $HERMES_HOME/zulip/stranger-replies.json; never to bots).
#
# The Zulip side: a "generic" bot (Personal settings > Bots), its API key
# in a runtime file, and subscriptions: a stream @-mention reaches only a
# subscribed bot, so `subscribe = "public"` joins every public stream at
# each start and each public stream created later (never a private one;
# add the bot to private streams by hand). Zulip also hands a generic bot
# a mention from a private stream it is not in (that one message only);
# it can answer there when its owner is subscribed.
# The bot's account reads public streams' history, the private streams it
# is in, its own DMs. Private streams follow privateStreams: by default
# (`on-mention`) the agent reads a private stream topic, its history and
# through the tools, only after an allowlisted user @-mentioned it there
# (unlocked topics persist in $HERMES_HOME/zulip/private-topics.json).
# That is a policy inside the agent, NOT a hard boundary: the API key
# itself can read every stream the bot is subscribed to.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.hyperhermes;
  hlib = import ../../lib/core.nix { inherit lib; };
  plugin = pkgs.callPackage ../../pkgs/hermes-zulip-plugin { };
  skill = import ../../lib/agent-skill.nix pkgs {
    name = "zulip";
    src = lib.fileset.toSource {
      root = ./skill;
      fileset = ./skill/SKILL.md;
    };
  };
  enabled = lib.filterAttrs (_: a: a.zulip.enable) cfg.agents;
in
{
  options.services.hyperhermes.agents = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { config, ... }:
        let
          z = config.zulip;
        in
        {
          options.zulip = {
            enable = lib.mkEnableOption "Zulip as this agent's chat front-end and Zulip tools";
            site = lib.mkOption {
              type = lib.types.str;
              example = "https://zulip.example.org";
              description = "URL of the Zulip server.";
            };
            email = lib.mkOption {
              type = lib.types.str;
              example = "agent-bot@zulip.example.org";
              description = "Email address of the agent's Zulip bot account.";
            };
            apiKeyFile = lib.mkOption {
              type = lib.types.str;
              example = "/run/secrets/zulip-api-key";
              description = "Runtime path of a file holding the bot's raw API key; never a store path.";
            };
            allowedUsers = lib.mkOption {
              type = lib.types.nonEmptyListOf lib.types.ints.positive;
              example = [ 8 ];
              description = ''
                Zulip user ids always allowed to command the agent. Users they
                add at runtime (through the agent, persisted in its state) come
                on top; these cannot be removed at runtime.
              '';
            };
            historyMessages = lib.mkOption {
              type = lib.types.ints.between 0 1000;
              default = 40;
              description = "Messages of the topic or DM before a mention, given to the agent as context (0: none).";
            };
            subscribe = lib.mkOption {
              type = lib.types.enum [
                "none"
                "public"
              ];
              default = "none";
              description = ''
                `public`: at each start the bot subscribes itself to every
                public, non-archived stream it is not in, and to each public
                stream created while it runs, so @-mentions there reach it.
                Never private streams.
              '';
            };
            privateStreams = lib.mkOption {
              type = lib.types.enum [
                "on-mention"
                "all"
                "none"
              ];
              default = "on-mention";
              description = ''
                Private (invite-only) streams. `on-mention`: a topic of a private
                stream becomes readable to the agent (its history, the Zulip
                tools, replies) once an allowlisted user @-mentions the bot in
                it; until then its messages are dropped unread and the tools
                refuse it. `all`: no gating. `none`: private streams are never
                read or answered. Unlocks are keyed by stream id and topic name:
                messages a member moves into an unlocked topic (or a topic
                renamed to an unlocked name) become readable. A policy inside
                the agent, not a boundary: the
                bot's API key reads every stream the bot is subscribed to.
              '';
            };
            strangerReply = lib.mkOption {
              type = lib.types.nullOr lib.types.singleLineStr;
              default = null;
              example = "Sorry, I only take requests from people on my allowlist.";
              description = ''
                Fixed reply, no LLM call, to a user off the allowlist who
                @-mentions or DMs the bot, posted in the same topic or DM: at
                most one per sender and conversation per hour and 20 per hour
                in all; never to bots. null: such messages get no answer.
              '';
            };
            homeChannel = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              example = "dm:8";
              description = ''
                Target of cron deliveries and hermes' notices: `<stream id>:<topic>`
                or `dm:<user ids>`. Default: a DM with the first of allowedUsers.
              '';
            };
          };

          config = lib.mkIf z.enable {
            secretEnv.ZULIP_API_KEY = z.apiKeyFile;
            environment = {
              ZULIP_SITE = z.site;
              ZULIP_EMAIL = z.email;
              ZULIP_ALLOWED_USERS = lib.concatMapStringsSep "," toString z.allowedUsers;
              ZULIP_HISTORY_MESSAGES = toString z.historyMessages;
              ZULIP_SUBSCRIBE = z.subscribe;
              ZULIP_PRIVATE_STREAMS = z.privateStreams;
              ZULIP_HOME_CHANNEL =
                if z.homeChannel != null then z.homeChannel else "dm:${toString (lib.head z.allowedUsers)}";
            }
            // lib.optionalAttrs (z.strangerReply != null) { ZULIP_STRANGER_REPLY = z.strangerReply; };
            skillDirs = [ "${skill}/share/skills" ];
            settings = {
              plugins.enabled = [ "zulip" ];
              # Shared platform keys (gateway/config_loader.py _SHARED_KEYS).
              zulip = {
                require_mention = true;
                gateway_restart_notification = false;
                unauthorized_dm_behavior = "ignore";
              };
              display = {
                # Global in hermes v0.23.0 (see the header).
                busy_input_mode = "queue";
                busy_ack_enabled = false;
                memory_notifications = "off";
                background_process_notifications = "off";
                platforms.zulip = {
                  tool_progress = "off";
                  tool_preview_length = 0;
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
              agent.gateway_notify_interval = 0;
            };
          };
        }
      )
    );
  };

  config = lib.mkIf (enabled != { }) {
    assertions = lib.concatLists (
      lib.mapAttrsToList (user: a: [
        {
          assertion = !lib.hasPrefix builtins.storeDir a.zulip.apiKeyFile;
          message = "services.hyperhermes.agents.${user}.zulip.apiKeyFile must be a runtime path outside the Nix store; the store is world-readable.";
        }
        {
          assertion = !a.lockedConfig;
          message = "services.hyperhermes.agents.${user}: zulip links a plugin into the agent's plugins/ and keeps its allowlist in the agent's state, which lockedConfig makes root's; set zulip.enable = false.";
        }
      ]) enabled
    );

    # Hermes discovers user plugins only under $HERMES_HOME/plugins: in the
    # home and in each named profile. Renewed before every start, after
    # core's preStart made the dir. A real directory in the link's place
    # would make `ln -sfn` link inside it: it goes (only plugin code).
    # A running dashboard loads the plugin too: it restarts with a plugin
    # change (../browser/camofox.nix).
    systemd.services = lib.mapAttrs' (
      user: _:
      lib.nameValuePair "hermes-dashboard-${user}" { restartTriggers = [ plugin ]; }
    ) enabled // lib.mapAttrs' (
      user: _:
      lib.nameValuePair "hermes-agent-${user}" {
        preStart = lib.mkAfter ''
          for home in ${hlib.stateDir user}/.hermes ${hlib.stateDir user}/.hermes/profiles/*/; do
            [ -d "$home" ] || continue
            plugins=''${home%/}/plugins
            mkdir -p "$plugins"
            if [ -d "$plugins/zulip" ] && [ ! -L "$plugins/zulip" ]; then rm -rf "$plugins/zulip"; fi
            ln -sfn ${plugin} "$plugins/zulip"
          done
        '';
      }
    ) enabled;
  };
}
