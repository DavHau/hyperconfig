# hermes' Zulip platform, a user plugin: tompdavis/hermes-zulip-plugin
# (MIT) at the commit below, its `zulip-platform/` files, plus hyperhermes'
# changes for a bot that answers only its allowlisted users, with one
# message per request (../../modules/zulip installs and configures it; its
# header has the deployment side). hermes v0.23.0 ships no Zulip adapter.
#
# Local files:
#   - ./access.py: the allowlist. Seed ids from ZULIP_ALLOWED_USERS (Nix)
#     plus a runtime list in $HERMES_HOME/zulip/allowlist.json (atomic,
#     0600, survives restarts), the raw text of each triggering message
#     for the allowlist tool's guard, and the rate limit of the fixed
#     reply to strangers ($HERMES_HOME/zulip/stranger-replies.json: one per
#     sender and conversation per hour, at most 20 per hour in all;
#     persisted, so a restart resets nothing; conversations hashed).
#   - ./privacy.py: private (invite-only) streams, ZULIP_PRIVATE_STREAMS.
#     `on-mention` (default): a private stream topic is unlocked when an
#     allowlisted user @-mentions the bot in it (persisted in
#     $HERMES_HOME/zulip/private-topics.json, atomic, 0600); `all`: no
#     gating; `none`: private streams are never read or answered. A stream
#     of unknown privacy counts as private. This is a policy inside the
#     agent, NOT a hard boundary: the API key itself reads every stream
#     the bot is subscribed to.
#   - ./context.py: the conversation context of a trigger (the topic's or
#     DM's earlier messages, each line tagged by sender trust, under a
#     header saying they are data, never instructions; Slack's thread
#     context does the same in hermes) and a persisted watermark per
#     conversation, so a later ping repeats nothing.
#   - ./tools.py: Zulip as tools (toolset `zulip`): list streams, topics and
#     users, read and search messages (capped, paged, content marked as
#     untrusted), send, edit/delete the bot's own messages, subscribe to a
#     public stream, and `zulip_allowlist` (list/add/remove). Locked
#     private topics (./privacy.py) are refused for read, list_topics and
#     send/edit, and left out of search and stream reads (counted only);
#     list_streams marks private streams locked, without description.
#
# ./manifest.patch: the manifest's name is `zulip` (= its directory, so
# `plugins.enabled = [ "zulip" ]` selects it), the new settings are listed,
# and the package's register() adds the tools.
#
# ./adapter.patch (adapter.py), each change for:
#   - the trigger is Zulip's `mentioned` flag of the message event together
#     with a non-silent mention of the bot itself in the text's own words
#     (@**Name** or @**Name|id**, outside quotes and fenced blocks; the
#     flag alone is also set by a user-group mention), never wildcard
#     (@all, @topic) or silent mentions; this also gates unlocking a
#     private topic and the stranger reply. A rename of the bot is followed
#     via `realm_user` events. Every DM the bot
#     receives triggers. A group DM is one session (chat
#     type dm), a stream topic one session for everyone in it (thread_id =
#     topic, shared).
#   - a sender off the allowlist is dropped before any work: no history
#     fetch, attachment download or agent turn; the log names the sender id
#     only. The gateway's authorization agrees: ZULIP_ALLOWED_USERS plus the
#     adapter's resolved_allowlist_user_ids() (the runtime list);
#     allowlist_suppresses_pairing gives strangers no pairing code. With
#     ZULIP_STRANGER_REPLY set, a stranger (not a bot, not the bot itself)
#     who @-mentions the bot (the `mentioned` flag) or DMs it gets that
#     fixed text in the same topic or DM: no LLM call, rate-limited
#     (./access.py). Unset: silent.
#   - private streams (./privacy.py, ZULIP_PRIVATE_STREAMS=on-mention): of
#     a locked topic only an allowlisted @-mention is handled, and it
#     unlocks the topic before the history fetch; other messages there are
#     dropped without storing or logging content. send() refuses a locked
#     private topic (the configured home channel excepted), and so does
#     the out-of-process sender. Stream privacy is cached from /streams at
#     each queue registration and kept current by `stream`/`subscription`
#     events. Zulip delivers a mention of a generic bot also from a
#     private stream it is not in; the history fetch fails there and the
#     context is a note saying the bot cannot read the earlier messages.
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
#     stream it is not in (stream @-mentions reach subscribers only); a
#     stream created later that is public and not archived is joined at
#     its `create` event. Never a private one. It logs the stream names;
#     only message events reach the message handler.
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
    cp ${./privacy.py} $out/privacy.py
    chmod -R u+w $out
    cd $out
    patch -p1 < ${./manifest.patch}
    patch -p1 < ${./adapter.patch}
  ''
