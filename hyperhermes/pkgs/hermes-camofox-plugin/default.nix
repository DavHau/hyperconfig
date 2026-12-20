# hermes' Camofox browser backend, a hermes plugin since hermes v0.23.0
# (Camofox left core, NousResearch/hermes-agent#143146): upstream's
# official `camofox` plugin at the commit hermes v1.0.8's catalog pins
# (plugin-catalog/camofox.yaml, version 1.2.3), plus hyperhermes' two tools in the
# plugin's `camofox` toolset (./camofox_extras.py, registered by
# ./register-extras.patch):
#   - browser_downloads: the files a page download starts, which
#     camofox-browser captures (GET /tabs/<id>/downloads), saved into the
#     working directory. NousResearch/hermes-agent#52939 asks for it.
#   - browser_solve_captcha: drives the captcha plugin of hyperhermes'
#     camofox-browser (../camofox-browser, POST /tabs/<id>/solve-captcha);
#     a challenge that drew no widget reads as this host's IP being
#     distrusted, a solver failure as "do not retry".
# and, also through ./register-extras.patch, every upstream browser tool
# wrapped (camofox_extras.extend_tool): browser_navigate takes `country`
# where the host has the residential proxy (the task's own residential
# context, `off` back; it replaced the browser_residential tool), notices
# block pages (a subagent's or cron run's own context switches to the proxy
# by itself, once per host and for that host only, never after a vault
# fill, capped per hour; others get `blocked` and `next`; off with
# HERMES_RESIDENTIAL_AUTO=0) and retries a cold-start 500 once; "no browser
# session" and "tab gone" errors name the URL to reopen.
# Both were patches of hermes core (tools/browser_camofox.py) up to
# v0.22.5. ./native-vision.patch: browser_vision attaches the screenshot
# for a main model with native vision (was a hunk of the core patch
# hermes-vision-every-model). The vault (browser_vault on the Camofox tab) is upstream's now:
# core's browser page backend seam plus the plugin's camofox_vault.py;
# ./vault-type.patch: trusted key input into a stamped card field (the vault's write ladder,
# core hermes-vault-fill-write-ladder.patch; server route vault-type).
# ./vault-frames.patch lets it reach the tab's hosted card-field iframes
# (core: hermes-vault-payment-iframe-page-backend.patch; server:
# ../camofox-browser/vault-frames-plugin). ./task-contexts.patch: subagents
# and cron runs browse in a context of their own (cookies, storage), not the
# agent's shared profile; browser_context switches explicitly.
# (Since plugin 1.2.x a cron job with browser.camofox.durable_agent_identity
# keeps upstream's per-job identity: it is its own context already.)
# ./checkout-tools.patch: what a card checkout needs: browser_vision says why
# the server refused a screenshot it could not mask (vault-filled fields),
# browser_click takes x/y for a point no ref reaches, browser_snapshot takes
# a scope and diff=true. ./popups.patch: browser_tabs, and every call follows
# a window the page opened (a 3-D Secure step) and returns when it closes;
# browser_console after a navigation race shows the new page.
#
# The plugin needs `requests` only, which the hermes venv has. hermes
# imports it as a package from $HERMES_HOME/plugins/camofox (the browser
# module links it there).
#
# passthru.installRecord: the entry of plugins/.install-metadata.json that
# `hermes plugins install camofox` would write, for the copy linked at
# plugins/camofox: the official catalog entry at its reviewed pin. `pinned`
# does not hold a catalog install back: `hermes plugins update camofox`
# re-pins to the live catalog's sha (hermes_cli/plugins_cmd_catalog.py
# cmd_update_catalog). That fails on the read-only store copy, and the
# browser module keeps plugins.auto_apply off; a hermes bump re-pins here.
# hermes accepts the plugin's browser page backend, through which
# browser_vault fills the Camofox tab, only from a plugin bundled with it
# or with such a record (hermes_cli/plugins_cmd_catalog.py
# login_backend_provenance_error).
{
  lib,
  runCommand,
  fetchFromGitHub,
  writeText,
}:
let
  src = fetchFromGitHub {
    owner = "NousResearch";
    repo = "hermes-official-plugins";
    rev = "29d4315d151fed9cd4c8c4e196f3dc5007ad4167";
    hash = "sha256-gQ2PulqgL9NOmeEW13YcGw/r2NHzUcITyYzFhKXVdF0=";
  };
  repo = "https://github.com/NousResearch/hermes-official-plugins";
  installRecord = writeText "hermes-camofox-install-record.json" (
    builtins.toJSON {
      pinned = true;
      revision = src.rev;
      source = repo;
      catalog = {
        name = "camofox";
        inherit repo;
        tier = "official";
        pin = src.rev;
        sha = src.rev;
      };
    }
  );
in
runCommand "hermes-camofox-plugin-1.2.3"
  {
    passthru = { inherit src installRecord; };
    meta.license = lib.licenses.mit;
  }
  ''
    mkdir $out
    # The plugin's files, not its tests or packaging metadata.
    cp ${src}/camofox/{__init__.py,plugin.yaml,LICENSE,camofox_*.py} $out/
    cp ${./camofox_extras.py} $out/camofox_extras.py
    chmod -R u+w $out
    cd $out
    patch -p1 < ${./register-extras.patch}
    patch -p1 < ${./native-vision.patch}
    patch -p1 < ${./vault-frames.patch}
    patch -p1 < ${./task-contexts.patch}
    patch -p1 < ${./checkout-tools.patch}
    patch -p1 < ${./action-feedback.patch}
    patch -p1 < ${./popups.patch}
    patch -p1 < ${./vault-type.patch}
  ''
