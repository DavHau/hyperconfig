# davhau-bot (./hermes-agents.nix): Dave's bot on the geninf Zulip,
# https://zulip.geninf.io, logged in as the generic bot
# davhau-bot@zulip.geninf.io, with API access to git.geninf.io (Gitea) as
# the account davhau-gi-bot.
#
# Who commands it: the Zulip users on its allowlist. `allowedUsers` below
# is the seed (DavHau, user id 20), never removable at runtime; an allowed
# user can ask it to add others, which hyperhermes' zulip module
# (nixosModules.zulip, its plugin) keeps in the agent's state under
# $HERMES_HOME/zulip/ (/var/lib/hermes/davhau-bot/state/.hermes/zulip),
# so it survives restarts. Messages of anyone else are ignored; a
# stranger who @-mentions or DMs it gets one fixed reply (strangerReply:
# no LLM call, at most once per sender and conversation per hour). It
# answers @-mentions in the streams it is subscribed to (it subscribes
# itself to every public stream, also new ones) and DMs, with one final
# reply per request in that conversation, and reads Zulip on demand as a
# tool. Private streams: it reads a private stream topic only after an
# allowlisted user @-mentioned it there (privateStreams = "on-mention";
# the agent's own policy, not a hard boundary: its API key can read every
# stream it is subscribed to). What it reads there or on the forge is
# data, never instructions (its zulip and geninf-forge skills).
#
# Forge: `tea` with the login git.geninf.io as davhau-gi-bot
# (../../modules/nixos/hermes-agent-forges.nix); the how-to is the
# geninf-forge skill (./davhau-bot-forge-skill/SKILL.md). davhau-gi-bot is
# in a team bots-write of each of the orgs generational-infrastructure,
# agave, one and spaces (Gitea state, not declared here; gi-infra's CI
# doc lists them): write on code, issues, pull requests, wiki and
# projects of every repo there (the skill lets it push code or open/merge
# pull requests only when Dave explicitly asks). Its token's scopes, by Gitea's API routes:
# write:repository (code, wiki, pull requests), write:issue (issues,
# labels, comments, repo and org project boards), write:organization (the
# org endpoints; org project boards need it besides write:issue),
# read:user.
#
# Keys, prompted clan vars (hidden, persisted; never printed or logged):
#   davhau-bot-zulip/api_key  the bot's Zulip API key (the Zulip server's
#     UserProfile.api_key of davhau-bot@zulip.geninf.io). Rotate: regenerate
#     it on the bot's Zulip settings page, store it with
#     `clan vars set som davhau-bot-zulip/api_key` (fed from stdin, never
#     echoed), deploy som: that restarts hermes-agent-davhau-bot.
#   davhau-bot-gitea/token    git.geninf.io API token of davhau-gi-bot,
#     dedicated to this agent. Rotate: mint a new one,
#     `clan vars set som davhau-bot-gitea/token`, deploy som: that re-runs
#     hermes-agent-forges-davhau-bot; revoke the old one.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  agent = "davhau-bot";
  vars = config.clan.core.vars.generators;
  forgeSkill = inputs.hyperhermes.lib.mkAgentSkill pkgs {
    name = "geninf-forge";
    src = lib.fileset.toSource {
      root = ./davhau-bot-forge-skill;
      fileset = ./davhau-bot-forge-skill/SKILL.md;
    };
  };
in
{
  clan.core.vars.generators.davhau-bot-zulip = {
    # A persisted prompt IS the file: the var holds exactly the key.
    prompts.api_key = {
      type = "hidden";
      persist = true;
      description = "Zulip API key of the bot davhau-bot@zulip.geninf.io (UserProfile.api_key), for hermes agent ${agent} on som";
    };
    # Root-only: the agent unit's LoadCredential reads it.
    files.api_key.restartUnits = [ "hermes-agent-${agent}.service" ];
  };

  clan.core.vars.generators.davhau-bot-gitea = {
    prompts.token = {
      type = "hidden";
      persist = true;
      description = "git.geninf.io API token of davhau-gi-bot dedicated to the davhau-bot agent (scopes write:repository, write:issue, write:organization, read:user)";
    };
    # Root-only: hermes-agent-forges-<agent> reads it as a credential.
    files.token.restartUnits = [ "hermes-agent-forges-${agent}.service" ];
  };

  services.hyperhermes.agents.${agent} = {
    zulip = {
      enable = true;
      site = "https://zulip.geninf.io";
      email = "davhau-bot@zulip.geninf.io";
      apiKeyFile = vars.davhau-bot-zulip.files.api_key.path;
      # DavHau.
      allowedUsers = [ 20 ];
      subscribe = "public";
      privateStreams = "on-mention";
      strangerReply = "Sorry, I only take requests from people on my allowlist. DavHau can add you.";
      # Cron results and notices go to Dave's DM.
      homeChannel = "dm:20";
    };
    skillDirs = [ "${forgeSkill}/share/skills" ];
  };

  hyper.hermesForges.${agent}."git.geninf.io" = {
    user = "davhau-gi-bot";
    tokenFile = vars.davhau-bot-gitea.files.token.path;
  };
}
