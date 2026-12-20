# Hermes One (https://github.com/fathah/hermes-desktop, MIT): a third-party
# Electron desktop app for Hermes Agent, built from source against
# nixpkgs' electron, as a remote-only client for hermes dashboards. Used by
# ../../modules/nixos/dave-desktop/hermes-one.nix.
#
# ./remote-models-all-configured.patch: a remote dashboard's model list
#   shows every explicitly configured provider (OpenRouter included), not
#   only the current one and user-defined endpoints.
# ./nix-remote-only.patch (tested by the build's vitest run):
#   - sign-in: a dashboard that advertises `native_pkce` (hermes'
#     /auth/native/*) is signed in through the user's own browser (RFC
#     8252, loopback redirect), its tokens stored as the dashboard's own
#     session cookies in the app's OAuth partition. Upstream only has an
#     embedded window, where a pocket-id passkey cannot be used;
#   - electron-updater never starts (Nix owns updates);
#   - the local Hermes Agent installer (upstream's install.sh into
#     ~/.hermes) and the Hermes Office setup (git clone + npm install)
#     refuse to run;
#   - no project `.env` is read from the working directory.
# ./session-model.patch (dashboard chats; tests in the build's checkPhase):
#   - the composer's model picker shows the model the session really runs
#     (its stored route via GET /api/sessions/{id}, then resume answers and
#     session.info), not the profile default, which only a brand-new chat
#     starts on. Upstream showed config.yaml's default for every chat
#     without a local pick;
#   - the app switches a chat's model only after the user picks one in that
#     chat, once (the pick is dropped when applied or refused), never on
#     open, reconnect or a plain send. Upstream re-applied the picker's value
#     (i.e. the default) with /model before every send;
#   - the switch first waits for the session's agent (a resumed chat's agent
#     is built in the background; a pick sent before it is up was replaced
#     by the stored route; the gateway's 30 s wait answers "still starting"
#     for a slow cold build, so that is asked again up to ~2 min, showing
#     "Starting agent…"), then goes through the gateway's `config.set
#     model` (queues the pick while a turn runs, reports a failed agent
#     build, asks before an expensive model via a confirm dialog) instead of
#     `slash.exec /model`, which on a runtime without an agent switched only
#     the slash worker and answered "Model switched"; it is checked against
#     the live agent afterwards. A custom-provider pick switches the same
#     way, without upstream's close+resume of the runtime first (extra
#     agent builds). On an Agent 1.0 shared gateway the pick goes through
#     upstream's own per-session `session.model` instead (since 0.8.0);
#   - a refused switch or a failed turn never replaces a saved chat with a
#     new session (that forked the conversation): the error shows, the
#     runtime is kept (refused switch) or the same chat is resumed (failed
#     turn), and the next send retries there.
#   Limits: Remote connections only for the stored route (SSH/local chats
#   show the session's model once Hermes reports it on the first resume);
#   the local per-session pick store is still written but no longer forces
#   a model on reopen.
# ./links-external.patch: every link opens in the system browser, only on
#   the user's click; the in-app "Web Preview" pane (a <webview>) and its
#   automatic opening on web tool events are gone.
# ./compact-activity.patch: each run of consecutive thoughts/tool calls in a
#   turn is one collapsed row ("Worked for 2m 14s · 14 thoughts · 18 tool
#   calls  Terminal ×7, …"; live timer and current step while running),
#   expandable to the detailed list; the answer text stays below it. Failed
#   tool calls (live status, or judged from history's stored result) show as
#   "· N failed" in the error colour and open the row.
# ./busy-input-steer.patch: a message sent while the agent works goes into
#   the running turn by the agent's own `display.busy_input_mode`
#   (`session.steer`/`session.redirect`, as the official Hermes Desktop does),
#   not into a local queue that only drained after the turn; a refusal (also
#   while an approval prompt is pending) goes to the Agent 1.0 gateway's own
#   queue (upstream's, since 0.8.0) for text-only messages, else to the local
#   queue, which now always drains. A steered message shows the user's own words,
#   not hermes' marker, after a history reload ("sent while working").
# ./system-notices.patch: hermes' own agent-facing messages, stored as
#   role=user (subagent results, background-process exits, the crash-recovery
#   note, compaction handoffs, model/personality switches), show as one
#   compact muted row ("Subagent result · deleg_…", "Background process
#   finished", "Resumed after restart", "Earlier conversation summarised")
#   that expands to the full text, not as the user's bubble; also live, as
#   soon as hermes announces a subagent result or a finished process
#   (`status.update` kind=process), without reopening the chat. Typed by
#   the dashboard's display_kind / display_metadata; hermes' message
#   prefixes only for untyped rows (a skill invocation shows just "/skill —
#   words", a legacy heartbeat is hidden). A failed turn's notice is an
#   error card. Steers stay busy-input-steer.patch's.
# ./chat-follow-bottom.patch: the transcript sticks to the bottom. Browser
#   scroll anchoring is off while following (when a new row made the history
#   window drop its oldest row, anchoring pulled the view up by that row's
#   height, which counted as the reader scrolling up: the sent message ended
#   half below the fold and follow stopped); sending (also a message queued
#   or steered into a running turn), Jump to latest and any content/viewport
#   resize while following pin the bottom before the frame paints; scrolling
#   back down resumes following within 80 px.
# What stays off without a patch: analytics (needs build-time
# VITE_ANALYTICS_* secrets, unset here), the Hermes One account (device
# login, only on a click; the wrappers point HERMES_API_URL at
# hermes-one-account.invalid instead of the built-in localhost:3002) and its
# cloud agent sync / inference key provisioning (only after that login).
# Chromium itself fetches its spell-check dictionary from Google
# (redirector.gvt1.com) on first start. The Discover tab still fetches the public registry
# (GitHub, registry.hermesone.org icons) when opened.
#
# Runtime: `electron <app dir>`; app.isPackaged is false for that, so the
# wrapper sets NODE_ENV=production and ELECTRON_IS_DEV=0 (the toolkit's
# is.dev would otherwise load ELECTRON_RENDERER_URL). better-sqlite3 is
# rebuilt against electron's headers (its prebuilds are for Node).
{
  lib,
  buildNpmPackage,
  fetchFromGitHub,
  electron_44,
  nodejs_22,
  node-gyp,
  makeWrapper,
  python3,
}:
let
  electron = electron_44;
in
buildNpmPackage rec {
  pname = "hermes-one";
  version = "0.8.0";

  src = fetchFromGitHub {
    owner = "fathah";
    repo = "hermes-desktop";
    rev = "v${version}";
    hash = "sha256-M1UZvEvm7UiPSpZAcSMRAGXI07dsSIPRpvPGR5nfpQI=";
  };

  patches = [
    ./nix-remote-only.patch
    ./remote-models-all-configured.patch
    ./links-external.patch
    ./compact-activity.patch
    ./busy-input-steer.patch
    ./session-model.patch
    ./system-notices.patch
    ./chat-follow-bottom.patch
  ];

  # ./remote-models-all-configured.patch's behaviour (and upstream's cases
  # for the same file); ./system-notices.patch's main-process side.
  postCheck = ''
    # These import the `electron` npm stub, which has no binary here.
    ELECTRON_OVERRIDE_DIST_PATH=${electron}/bin \
    node node_modules/vitest/vitest.mjs run \
      tests/remote-models.test.ts src/main/remote-models.ipc.test.ts
    # ./busy-input-steer.patch's behaviour (the history test imports the
    # electron stub as well).
    ELECTRON_OVERRIDE_DIST_PATH=${electron}/bin \
    node node_modules/vitest/vitest.mjs run \
      src/renderer/src/screens/Chat/Chat.busy-steer.test.tsx \
      src/renderer/src/screens/Chat/hooks/useDashboardChatTransport.busy-steer.test.tsx \
      src/main/sessions.steer-history.test.ts \
      tests/system-notices-history.test.ts
  '';

  npmDepsHash = "sha256-U0m3zjKGGz/RAFCC+4N8IN/QJ6WFRew0GM/aT5sMk30=";
  nodejs = nodejs_22;

  # postinstall downloads electron and runs electron-builder; neither here.
  npmFlags = [ "--ignore-scripts" ];
  makeCacheWritable = true;

  env = {
    ELECTRON_SKIP_BINARY_DOWNLOAD = "1";
    npm_config_build_from_source = "true";
  };

  nativeBuildInputs = [
    makeWrapper
    python3
  ];

  buildPhase = ''
    runHook preBuild

    # better-sqlite3 against this electron's ABI (its prebuilds are Node's).
    rm -rf node_modules/better-sqlite3/prebuilds
    (cd node_modules/better-sqlite3 && \
      ${lib.getExe node-gyp} rebuild --release \
        --runtime=electron --target=${electron.version} \
        --nodedir=${electron.headers} --disturl="" --offline)

    npm run typecheck
    node node_modules/electron-vite/bin/electron-vite.js build

    runHook postBuild
  '';

  doCheck = true;
  checkPhase = ''
    runHook preCheck
    # The patch's behaviour, plus upstream's own OAuth boundary tests.
    node node_modules/vitest/vitest.mjs run \
      tests/remote-oauth-native.test.ts tests/remote-oauth.test.ts \
      src/renderer/src/components/AgentMarkdown.links-external.test.tsx \
      src/renderer/src/screens/Chat/activityRuns.test.tsx \
      src/renderer/src/screens/Chat/MessageList.test.tsx \
      src/renderer/src/screens/Chat/hooks/useDashboardChatTransport.test.tsx \
      src/renderer/src/screens/Chat/Chat.connection-config.test.tsx \
      src/renderer/src/screens/Chat/systemNotices.test.tsx \
      src/renderer/src/screens/Chat/hooks/useChatScroll.test.tsx \
      src/renderer/src/screens/Chat/hooks/useChatScroll.follow.test.tsx
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall

    app=$out/share/hermes-one
    mkdir -p $app $out/bin $out/share/icons/hicolor/512x512/apps
    cp -r out resources package.json LICENSE $app/
    npm prune --omit=dev --no-audit --no-fund --ignore-scripts
    cp -r node_modules $app/
    rm -rf $app/node_modules/electron $app/node_modules/.bin
    # Only the addon itself; the build tree and sqlite's objects are dead weight.
    bsq=$app/node_modules/better-sqlite3
    mv $bsq/build/Release/better_sqlite3.node $TMPDIR/
    rm -rf $bsq/build $bsq/deps $bsq/src
    install -Dm755 $TMPDIR/better_sqlite3.node $bsq/build/Release/better_sqlite3.node
    install -Dm644 resources/icon.png $out/share/icons/hicolor/512x512/apps/hermes-one.png

    makeWrapper ${lib.getExe electron} $out/bin/hermes-one \
      --add-flags $app \
      --add-flags "--enable-features=WaylandWindowDecorations" \
      --add-flags "\''${NIXOS_OZONE_WL:+\''${WAYLAND_DISPLAY:+--ozone-platform=wayland}}" \
      --set NODE_ENV production \
      --set ELECTRON_IS_DEV 0 \
      --unset ELECTRON_RENDERER_URL \
      --set HERMES_API_URL https://hermes-one-account.invalid \
      --run 'export HERMES_HOME="''${HERMES_HOME:-$HOME/.local/share/hermes-one}"' \
      --unset MAIN_VITE_HERMES_API_URL

    runHook postInstall
  '';

  passthru = { inherit electron; };

  meta = {
    description = "Hermes One, a third-party desktop app for Hermes Agent (remote-only build)";
    homepage = "https://github.com/fathah/hermes-desktop";
    license = lib.licenses.mit;
    platforms = [ "x86_64-linux" ];
    mainProgram = "hermes-one";
  };
}
