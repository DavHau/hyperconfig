# hermes' Zulip platform, a user plugin: tompdavis/hermes-zulip-plugin
# (MIT) at the commit below, its `zulip-platform/` files, plus hyperhermes'
# changes for a bot that answers only its allowlisted users, with one
# message per request (../../modules/zulip installs and configures it; its
# header has the deployment side). hermes v0.23.0 ships no Zulip adapter.
#
# Local files:
#   - ./access.py: the allowlist. Seed ids from ZULIP_ALLOWED_USERS (Nix)
#     plus a runtime list in $HERMES_HOME/zulip/allowlist.json (atomic,
#     0600, survives restarts), and the raw text of each triggering message
#     for the allowlist tool's guard.
#   - ./context.py: the conversation context of a trigger (the topic's or
#     DM's earlier messages, each line tagged by sender trust, under a
#     header saying they are data, never instructions; Slack's thread
#     context does the same in hermes) and a persisted watermark per
#     conversation, so a later ping repeats nothing.
#   - ./tools.py: Zulip as tools (toolset `zulip`): list streams, topics and
#     users, read and search messages (capped, paged, content marked as
#     untrusted), send, edit/delete the bot's own messages, subscribe to a
#     public stream, and `zulip_allowlist` (list/add/remove).
#
# ./manifest.patch: the manifest's name is `zulip` (= its directory, so
# `plugins.enabled = [ "zulip" ]` selects it), the new settings are listed,
# and the package's register() adds the tools.
#
# ./adapter.patch (adapter.py), each change for:
#   - the trigger is Zulip's `mentioned` flag of the message event, never
#     wildcard (@all, @topic) or silent mentions, nor the name in the text;
#     every DM the bot receives triggers. A group DM is one session (chat
#     type dm), a stream topic one session for everyone in it (thread_id =
#     topic, shared).
#   - a sender off the allowlist is dropped before any work: no history
#     fetch, attachment download or agent turn; the log names the sender id
#     only. The gateway's authorization agrees: ZULIP_ALLOWED_USERS plus the
#     adapter's resolved_allowlist_user_ids() (the runtime list);
#     allowlist_suppresses_pairing gives strangers no pairing code.
#   - the topic's/DM's last ZULIP_HISTORY_MESSAGES (default 40) messages
#     before the trigger go into MessageEvent.channel_context (./context.py),
#     never into the message text. The context is optional: a failed or
#     slow (10 s) fetch logs a warning and the request goes on without it;
#     the watermark moves only after a successful fetch.
#   - one message per reply: a reply over Zulip's 10000 characters is its
#     head plus the full text uploaded as reply.md and linked
#     (splits_long_messages, so hermes hands send() the whole reply), not
#     several messages. `dm:<ids>` is a send target (a home channel).
#   - ZULIP_SUBSCRIBE=public: after each event-queue registration (connect,
#     and re-registration after BAD_EVENT_QUEUE_ID, when events may have
#     been missed) the bot subscribes itself to every public, non-archived
#     stream it is not in (stream @-mentions reach subscribers only); the
#     queue also takes `stream` events, and a stream created later that is
#     public and not archived is joined at its `create` event. Never a
#     private one. It logs the stream names; only message events reach
#     the message handler.
#   - registration: allow_update_command off (the store copy cannot be
#     updated from chat), display_tier "minimal" (no progress or interim
#     messages by default), a platform hint on the one final reply and on
#     untrusted content.
#   - describe_proxy_error / env_proxy_for_redaction: upstream imports them
#     from a hermes newer than v0.23.0; without them the exception text is
#     the error, as before them.
# Upstream's SSRF guards on inbound uploads stay as they are.
#
# aiohttp and httpx only, both in the hermes venv. hermes imports the plugin
# as a package from $HERMES_HOME/plugins/zulip. The offline check
# ../../checks/zulip-plugin runs upstream's tests (adapted where these
# changes alter behaviour) and ours against a fake Zulip.
{
  lib,
  runCommand,
  fetchFromGitHub,
}:
let
  src = fetchFromGitHub {
    owner = "tompdavis";
    repo = "hermes-zulip-plugin";
    rev = "a157f6df99a3a752b2e3c81518d8b37b03bca3fa";
    hash = "sha256-VNvUw6q4IPViqn6DoT3g0ptZyTY//XfO/1M7ci1zr0I=";
  };
in
runCommand "hermes-zulip-plugin-1.0.0"
  {
    passthru = { inherit src; };
    meta.license = lib.licenses.mit;
  }
  ''
    mkdir $out
    # The plugin's files, not its tests or packaging metadata.
    cp ${src}/zulip-platform/{__init__.py,adapter.py,plugin.yaml} ${src}/LICENSE $out/
    cp ${./access.py} $out/access.py
    cp ${./context.py} $out/context.py
    cp ${./tools.py} $out/tools.py
    chmod -R u+w $out
    cd $out
    patch -p1 < ${./manifest.patch}
    patch -p1 < ${./adapter.patch}
  ''
