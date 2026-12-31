# camofox-browser: the REST server around Camoufox that hermes' Camofox
# browser backend talks to. Nothing is fetched at runtime: the browser is a
# Nix Camoufox (CAMOUFOX_EXECUTABLE), the default uBlock addon is excluded
# by the caller, and no install script runs.
#
# Plugins added: ./captcha-plugin (POST /tabs/:tabId/solve-captcha, in nested
# frames too, and POST /tabs/:tabId/click-at),
# CaptchaKraken's driver on a tab's live page, with its engine from
# pkgs/captchakraken; it answers only when the unit sets VLLM_BASE_URL.
# ./vault-frames-plugin (POST /tabs/:tabId/vault-frames[/:frameId/evaluate],
# /tabs/:tabId/vault-evaluate): the tab's direct child iframes for
# browser_vault's hosted card-field fill, and every vault script, run only in
# Camoufox's isolated world (pkgs/hermes-camofox-plugin/vault-frames.patch);
# the fields a vault script filled are masked in every screenshot and
# snapshot the server returns (./vault-frames-plugin/mask.js, through the
# core's capture guards: ./capture-guard.patch), or the capture is refused.
# ./residential-plugin: a userId ending in `-residential-<cc>` browses through
# the host's residential proxy (RESIDENTIAL_PROXY_URL) on a sticky exit of
# its own, for hermes' browser_navigate `country` (and its automatic switch
# on a block page). ./task-contexts-plugin removes the
# saved state of the per-task contexts hermes opens (children, cron runs,
# residential) that their task never deleted. ./tab-recycle-own-group.patch:
# at the tab cap a task recycles its own oldest tab before another task's.
# ./agent-actions.patch: click by visible text, wait for a text, and errors
# that say what to fix (for hermes' ../hermes-camofox-plugin/action-feedback.patch).
# ./popups.patch: windows a page opens are allowed (Firefox's popup blocker
# off) and listed with their opener; a network failure says so (for hermes'
# browser_tabs, ../hermes-camofox-plugin/popups.patch).
# ./downloads.patch: script-built (blob:) downloads are saved by the browser,
# and one over the 50 MiB limit is listed with its size (for hermes'
# browser_downloads, ../hermes-camofox-plugin/camofox_extras.py).
# ./external-cache.patch: the camoufox-js cache made for CAMOUFOX_EXECUTABLE
# (symlinks into the bundle, its version.json) is re-pointed when the bundle
# changes; 1.19 refused every launch after a Camoufox upgrade instead.
# ./launch-failure.patch: a browser that cannot start says why (/health 503
# launch_failed, routes 503 browser_launch_failed with the error), and with
# CAMOFOX_LAUNCH_FAILURE_EXIT_MS the server exits 3 once it kept failing.
# ./no-answer.patch: a site that takes no connection or never answers the TLS
# handshake says so (network_error no_answer), apart from a slow page.
{
  lib,
  buildNpmPackage,
  callPackage,
  fetchFromGitHub,
  nodejs,
}:
let
  captchakraken = callPackage ../captchakraken/js.nix { };
in
buildNpmPackage (finalAttrs: {
  pname = "camofox-browser";
  version = "1.19.0";

  src = fetchFromGitHub {
    owner = "jo-inc";
    repo = "camofox-browser";
    tag = "v${finalAttrs.version}";
    hash = "sha256-pTfAcYBgXGCvZfxXTduqOHjx3+w0jB/zv3sPs26476E=";
  };
  npmDepsHash = "sha256-p0kdCqBthG8pWHCBwNhCd0l7GHmRZ8Hf8img16X+lXU=";

  patches = [
    ./challenge-wait.patch
    ./plugin-tab-access.patch
    ./tab-recycle-own-group.patch
    ./capture-guard.patch
    ./agent-actions.patch
    ./popups.patch
    ./downloads.patch
    ./external-cache.patch
    ./launch-failure.patch
    ./no-answer.patch
  ];

  # Crash reports go to a public relay unless opted out: off unless opted
  # in. The YouTube plugin shells out to a downloaded yt-dlp.
  #
  # Xvfb runs with -ac; its abstract socket would let any local uid onto
  # the display, so only the filesystem socket (in the caller's /tmp)
  # stays. Orphan cleanup matches Xvfb wherever it is installed.
  #
  # Nothing here needs the dev tree, so it goes from package.json and the
  # lockfile. The `overrides` stay: 1.19's lockfile resolves the runtime
  # tree (glob, minimatch, ...) through them, and npm ci without them would
  # ask the registry.
  postPatch = ''
    substituteInPlace lib/config.js --replace-fail \
      "process.env.CAMOFOX_CRASH_REPORT_ENABLED !== 'false'" \
      "process.env.CAMOFOX_CRASH_REPORT_ENABLED === 'true'"
    substituteInPlace camofox.config.json --replace-fail \
      '"youtube": { "enabled": true }' '"youtube": { "enabled": false }' \
      --replace-fail '"persistence": { "enabled": true },' \
      '"persistence": { "enabled": true }, "captcha": { "enabled": true }, "vault-frames": { "enabled": true }, "residential": { "enabled": true }, "task-contexts": { "enabled": true },'
    mkdir plugins/captcha plugins/vault-frames plugins/residential plugins/task-contexts
    cp ${./captcha-plugin/index.js} plugins/captcha/index.js
    cp ${./vault-frames-plugin/index.js} plugins/vault-frames/index.js
    cp ${./vault-frames-plugin/mask.js} plugins/vault-frames/mask.js
    cp ${./vault-frames-plugin/png.js} plugins/vault-frames/png.js
    cp ${./residential-plugin/index.js} plugins/residential/index.js
    cp ${./task-contexts-plugin/index.js} plugins/task-contexts/index.js
    # 1.19's storage-state export (every cookie, HttpOnly session cookies
    # included), localStorage writes for any origin and per-tab init scripts
    # are refused over the API: the agent holds the access key, and a login a
    # vault fill made must not be handed out as a cookie jar, nor a script
    # outlive the page next to vault-filled fields. (The persistence plugin's
    # storage-state.json is the agent's own uid's file; the vnc plugin's copy
    # of the export route is off with the plugin.) The persistence plugin's
    # DELETE storage_state (task-contexts' cleanup) stays.
    substituteInPlace server.js \
      --replace-fail "app.get('/sessions/:userId/storage_state', authMiddleware()," \
        "app.get('/sessions/:userId/storage_state', refusedRoute," \
      --replace-fail "app.post('/sessions/:userId/local-storage', authMiddleware()," \
        "app.post('/sessions/:userId/local-storage', refusedRoute," \
      --replace-fail "app.post('/tabs/:tabId/init-script', authMiddleware()," \
        "app.post('/tabs/:tabId/init-script', refusedRoute," \
      --replace-fail "app.use(accessKeyMiddleware(CONFIG));" \
        "app.use(accessKeyMiddleware(CONFIG));
    const refusedRoute = (req, res) => res.status(403).json({ error: 'This route is turned off here.', code: 'route_disabled' });"
    substituteInPlace server.js --replace-fail \
      "const args = super.xvfb_args;" \
      "const args = [...super.xvfb_args, '-nolisten', 'local'];"
    substituteInPlace lib/process-ownership.js --replace-fail \
      '\/usr\/bin\/Xvfb\b' '\/bin\/Xvfb\b'
    ${lib.getExe nodejs} -e '
      const fs = require("fs");
      const p = JSON.parse(fs.readFileSync("package.json"));
      delete p.devDependencies;
      p.files.push("plugins/captcha/index.js", "plugins/vault-frames/index.js", "plugins/vault-frames/mask.js", "plugins/vault-frames/png.js", "plugins/residential/index.js", "plugins/task-contexts/index.js");
      fs.writeFileSync("package.json", JSON.stringify(p, null, 2));
      const l = JSON.parse(fs.readFileSync("package-lock.json"));
      delete l.packages[""].devDependencies;
      for (const [k, v] of Object.entries(l.packages)) if (v.dev) delete l.packages[k];
      fs.writeFileSync("package-lock.json", JSON.stringify(l, null, 2));
    '
  '';

  # The postinstall downloads Camoufox, and no native module is used.
  npmFlags = [ "--ignore-scripts" ];
  npmRebuildFlags = [ "--ignore-scripts" ];
  # Nothing to compile; the Makefile only downloads a browser.
  dontBuild = true;

  # The driver is a package of its own, beside the server's dependencies.
  postInstall = ''
    ln -s ${captchakraken}/lib/node_modules/captchakraken \
      $out/lib/node_modules/@askjo/camofox-browser/node_modules/captchakraken
  '';

  passthru = { inherit captchakraken; };

  meta = {
    description = "REST browser server for AI agents on Camoufox";
    homepage = "https://github.com/jo-inc/camofox-browser";
    license = lib.licenses.mit;
    mainProgram = "camofox-browser";
  };
})
