# Hermes Desktop (Electron) app build + wrapper.
#
# Vendored from hermes-agent nix/desktop.nix, last diffed at v1.1.2;
# diff against upstream when bumping the input. Upstream now takes the
# node-pty headers from `electron.headers` itself, which is what lets this
# copy build against the caller's electron. What differs:
#   - the desktop-entry script comes from the injected hermesSrc (upstream's
#     ../ sibling paths resolve to nothing here);
#   - model picker rows show the full model name, prices on a second line
#     (./patches/desktop-model-row-full-name.patch);
#   - the `hermes://session/<id>` deep link
#     (./patches/desktop-session-deeplink.patch);
#   - picking a never-signed-in OAuth gateway runs the interactive sign-in
#     (./patches/desktop-oauth-first-login.patch);
#   - every link opens in the system browser, never the in-app Browser pane,
#     and only on the user's click: the agent's preview.open and its
#     drive_preview clicks only offer the link, a page's own redirect (or
#     mailto:/custom scheme) is blocked
#     (./patches/desktop-links-external.patch);
#   - PageUp/PageDown work from the composer (the follow/reading-position
#     half of the patch is upstream's reader hold since v1.0.8)
#     (./patches/desktop-thread-reading-anchor.patch);
#   - the JSON bodies upstream holds for revalidation (it does gzip and
#     ETags itself since v1.1.0) are dropped on sign-out
#     (./patches/desktop-messages-revalidate.patch);
#   - a profile with no local recents (an agent reached only through its
#     API server or a chat platform) opens its platform sections instead
#     of hiding its whole history behind collapsed headers
#     (./patches/desktop-messaging-auto-open.patch);
#   - a streaming answer commits 10x/s instead of 30x/s and decorative
#     loops sleep while the window is unfocused
#     (./patches/desktop-streaming-heat.patch);
#   - after a backend restart the subagent rows of the chat's previous
#     runtime end with their runs instead of showing as running
#     (./patches/desktop-superseded-subagents.patch);
#   - each row of the subagent list above the composer names its model
#     (./patches/desktop-subagent-model.patch);
#   - a queue the user's Stop paused goes on with their next message in the
#     chat, oldest first, and an Esc that closes something else neither stops
#     the turn nor pauses the queue
#     (./patches/desktop-queue-unpark-on-send.patch); that pause holds in every
#     window of the app (./patches/desktop-queue-pause-all-windows.patch), and
#     no window sends a message again that another one is steering
#     (./patches/desktop-queue-steer-all-windows.patch);
#   - editing, restoring or regenerating a message ends no background job
#     (./patches/desktop-rewind-keeps-jobs.patch);
#   - the wrapper symlinks the renderer instead of copying it (below);
#   - no extraEnv/extraRun: nothing here sets them.
#
# `hermesAgent` is the fully-built `.#default` package — it ships the
# `hermes` binary with the venv, runtime PATH, bundled skills/plugins, etc.
# already wired up.  We point the desktop at it via the existing
# `HERMES_DESKTOP_HERMES` override env var, so the desktop's resolver
# uses our fully wrapped binary before the mutable managed install.
# No reimplementation of the agent resolution in this wrapper.
{
  lib,
  stdenv,
  makeWrapper,
  hermesNpmLib,
  electron,
  hermesAgent,
  installStampFile,
  generatedIcons,
  hermesSrc,
  python3,
  ...
}:
let
  wrapperArgs = [
    "--add-flags"
    "--enable-features=WaylandWindowDecorations"
    "--add-flags"
    "${placeholder "out"}/share/hermes-desktop"
    "--set"
    "HERMES_DESKTOP_HERMES"
    (lib.getExe hermesAgent)
    "--set"
    "ELECTRON_IS_DEV"
    "0"
  ];

  # node-pty ships no Electron-tagged prebuild we can trust to match this
  # exact nixpkgs electron version, so it's always compiled from source
  # against Electron's own headers (not whatever Node ran `pnpm`).
  targetPlatform =
    if stdenv.hostPlatform.isDarwin then
      "darwin"
    else if stdenv.hostPlatform.isLinux then
      "linux"
    else
      throw "hermes-desktop: unsupported host platform for node-pty staging";

  targetArch =
    if stdenv.hostPlatform.isAarch64 then
      "arm64"
    else if stdenv.hostPlatform.isx86_64 then
      "x64"
    else
      throw "hermes-desktop: unsupported host arch for node-pty staging";

  # Build the renderer (dist/ + electron/ + package.json).
  renderer = hermesNpmLib.buildPnpmPackage {
    dirs = [
      "apps/desktop"
      "apps/shared"
      "pm/lock.json"
      "scripts/build/desktop.mjs"
      "scripts/build/freshness.mjs"
      "scripts/build/frontend-common.mjs"
      # product-identity.cjs resolves the channel request through the
      # packaging helper (and its content-types table).
      "scripts/msix-shared.mjs"
      "scripts/release-content-types.json"
      # The checkPhase's vitest configs import it (upstream's own package
      # runs no vitest, so its list lacks them); CI=1 below keeps it from
      # running the slot helper.
      "scripts/vitest-worker-slots.mjs"
      "scripts/worker_slots.py"
    ];
    pname = "hermes-desktop-renderer";

    # node-gyp's build interpreter.
    nativeBuildInputs = [ python3 ];

    doCheck = true;

    # hermesNpmLib's source drops every *.test.* file; restore the upstream
    # tests ./patches/desktop-model-row-full-name.patch and
    # ./patches/desktop-streaming-heat.patch update or rely on (the
    # checkPhase runs them).
    prePatch = ''
      install -m644 ${hermesSrc}/apps/desktop/src/app/shell/model-catalog-menu.test.tsx \
        apps/desktop/src/app/shell/model-catalog-menu.test.tsx
      install -m644 ${hermesSrc}/apps/desktop/src/lib/renderer-loop-pause.test.ts \
        apps/desktop/src/lib/renderer-loop-pause.test.ts
      for t in stream-flush delta-flush; do
        install -m644 ${hermesSrc}/apps/desktop/src/app/session/hooks/use-message-stream/$t.test.tsx \
          apps/desktop/src/app/session/hooks/use-message-stream/$t.test.tsx
      done
      # ./patches/desktop-rewind-target.patch updates upstream's restore tests.
      install -m644 ${hermesSrc}/apps/desktop/src/app/session/hooks/use-prompt-actions/index.test.tsx \
        apps/desktop/src/app/session/hooks/use-prompt-actions/index.test.tsx
      install -m644 ${hermesSrc}/apps/desktop/src/app/chat/session-tile-actions.test.ts \
        apps/desktop/src/app/chat/session-tile-actions.test.ts
      # ./patches/desktop-subagent-model.patch: its popover test, and upstream's
      # tests of the rows, the roster and the summary it extends.
      for t in app/chat/sidebar/portal/portal-subagent-popover.test.tsx \
        app/chat/composer/status-stack/subagent-section.test.tsx \
        app/chat/composer/status-stack/durable-projection.test.tsx \
        store/live-work-roster.test.ts store/session-subagent-summary.test.ts; do
        install -m644 ${hermesSrc}/apps/desktop/src/$t apps/desktop/src/$t
      done
      # ./patches/desktop-rewind-keeps-jobs.patch: upstream's expected the kill.
      for t in app/session/hooks/use-prompt-actions/index.background-interrupt.test.tsx \
        store/composer-status.test.ts store/composer-status-durable.test.ts; do
        install -m644 ${hermesSrc}/apps/desktop/src/$t apps/desktop/src/$t
      done
      # ./patches/desktop-queue-unpark-on-send.patch updates the paused label
      # in one of upstream's queue tests; the others guard what it builds on.
      for t in store/composer-queue.test.ts app/chat/composer/queue-slot.test.tsx \
        app/chat/composer/queue-hold.test.ts \
        app/chat/composer/hooks/use-composer-queue.test.tsx \
        app/chat/composer/hooks/use-composer-submit.test.tsx \
        app/session/hooks/use-background-queue-drain.test.tsx \
        components/assistant-ui/clarify/clarify-set-form.test.tsx; do
        install -m644 ${hermesSrc}/apps/desktop/src/$t apps/desktop/src/$t
      done
    '';

    # `hermes-desktop hermes://session/<id>` opens that chat, and a second
    # launch switches the running window to it. Picking an OAuth gateway
    # without a session (a newly added agent) signs in interactively
    # instead of failing behind a hidden silent-login window. The patch
    # headers name what upstream lacks; building packages.hermes-desktop
    # proves they apply to the pinned input (and typechecks them).
    patches = [
      ./patches/desktop-model-row-full-name.patch
      ./patches/desktop-session-deeplink.patch
      ./patches/desktop-oauth-first-login.patch
      ./patches/desktop-links-external.patch
      ./patches/desktop-thread-reading-anchor.patch
      # Large attachments stream to the dashboard's upload route (1 GiB).
      ./patches/desktop-chat-upload-1g.patch
      # API-only agents (voice) show their conversations without a click.
      ./patches/desktop-messaging-auto-open.patch
      # Streaming costs ~1/3 of the CPU it did: 10 commits/s, no infinite
      # glow, decorative loops sleep while unfocused.
      ./patches/desktop-streaming-heat.patch
      # Restore cuts at the clicked row (its durable id, never a runtime
      # ordinal); a deeper cut asks with the gateway's numbers; Undo toast.
      # Gateway half: ../../modules/core/patches/hermes-rewind-guard.patch.
      ./patches/desktop-rewind-target.patch
      ./patches/desktop-messages-revalidate.patch
      # Finished subagents leave the panel after a backend restart.
      ./patches/desktop-superseded-subagents.patch
      # Writing on in a chat releases the queue an earlier Stop paused.
      ./patches/desktop-queue-unpark-on-send.patch
      # That pause holds, and is released, in every window.
      ./patches/desktop-queue-pause-all-windows.patch
      # A queued message being steered is not sent again by another window.
      ./patches/desktop-queue-steer-all-windows.patch
      # Each subagent row names the model it runs on. Server half:
      # ../../modules/core/patches/hermes-subagent-live-model.patch.
      ./patches/desktop-subagent-model.patch
      # An edit, restore or regenerate leaves running jobs alone. Gateway half:
      # ../../modules/core/patches/hermes-job-stop-confirmed.patch.
      ./patches/desktop-rewind-keeps-jobs.patch
    ];

    buildPhase = ''
      runHook preBuild

      patchShebangs .

      # Compile node-pty against the exact Electron runtime this derivation
      # ships. `electron.headers` cannot drift from `electron.version`; the
      # sandbox has no network for node-gyp's --disturl path.
      ${lib.getExe hermesNpmLib.node-gyp} rebuild \
        --directory=apps/desktop/node_modules/node-pty \
        --build-from-source \
        --runtime=electron \
        --target=${electron.version} \
        --arch=${targetArch} \
        --nodedir=${electron.headers} \
        --disturl="" \
        --offline

      node apps/desktop/scripts/stage-native-deps.mjs \
        --source "$PWD" --out "$TMPDIR/desktop-native-deps" \
        --platform ${targetPlatform} --arch ${targetArch}
      node scripts/build/desktop.mjs \
        --source "$PWD" --out "$PWD/apps/desktop/dist" \
        --icons ${generatedIcons} --stamp ${installStampFile} \
        --native-deps "$TMPDIR/desktop-native-deps" \
        --platform ${targetPlatform} --typecheck

      runHook postBuild
    '';

    checkPhase = ''
      runHook preCheck

      pushd apps/desktop

        node scripts/assert-dist-built.mjs

        # vitest's own worker sizing, no machine-wide slot pool (a helper
        # with flock on a host path) in the sandbox.
        export CI=1

        # ./patches/desktop-model-row-full-name.patch's behaviour, plus
        # upstream's catalog-menu tests it updates.
        node node_modules/vitest/vitest.mjs run --project ui \
          src/app/shell/model-catalog-menu.full-name.test.tsx \
          src/app/shell/model-catalog-menu.test.tsx

        # ./patches/desktop-oauth-first-login.patch's behaviour, with
        # upstream's own vitest setup.
        node node_modules/vitest/vitest.mjs run --project ui \
          src/store/connections-oauth-first-login.test.ts \
          src/store/preview-links-external.test.ts
        # ./patches/desktop-messaging-auto-open.patch: platform sections open
        # when the scope has no local recents, collapse sticks.
        node node_modules/vitest/vitest.mjs run --project ui \
          src/app/chat/sidebar/messaging-auto-open.test.tsx
        # ./patches/desktop-rewind-target.patch: Restore cuts at the clicked
        # row (durable id; a windowed list and renamed ids do not re-aim
        # it), never pre-confirms, asks with the gateway's numbers, Undo.
        node node_modules/vitest/vitest.mjs run --project ui \
          src/app/session/hooks/use-prompt-actions/restore-target.test.tsx \
          src/app/session/hooks/use-prompt-actions/index.test.tsx \
          src/app/chat/session-tile-actions.test.ts
        # ./patches/desktop-streaming-heat.patch: unfocused windows pause
        # decorative loops; the flush floor and its adaptive gap; deltas
        # still flush with rAF parked.
        node node_modules/vitest/vitest.mjs run --project ui \
          src/lib/renderer-loop-pause.test.ts \
          src/app/session/hooks/use-message-stream/delta-flush.test.tsx \
          src/app/session/hooks/use-message-stream/stream-flush.test.tsx
        # ./patches/desktop-superseded-subagents.patch: rows of a chat's
        # previous runtime end with their runs, other owners' never.
        node node_modules/vitest/vitest.mjs run --project ui \
          src/store/superseded-subagents.test.ts \
          src/app/chat/composer/status-stack/superseded-subagents.test.tsx
        # ./patches/desktop-subagent-model.patch: live, queued and seeded rows
        # name their model, follow a change of it, and show none when unknown.
        node node_modules/vitest/vitest.mjs run --project ui --project ui-node \
          src/app/chat/composer/status-stack/subagent-model.test.tsx \
          src/app/chat/composer/status-stack/subagent-section.test.tsx \
          src/app/chat/composer/status-stack/durable-projection.test.tsx \
          src/app/chat/sidebar/portal/portal-subagent-popover.test.tsx \
          src/store/live-work-roster.test.ts \
          src/store/session-subagent-summary.test.ts
        # ./patches/desktop-queue-unpark-on-send.patch: any message of the
        # user's own releases a paused queue in order; Stop still holds it;
        # an Esc that closes something else does neither.
        node node_modules/vitest/vitest.mjs run --project ui \
          src/app/chat/composer/paused-queue-release.test.tsx \
          src/app/chat/composer/hooks/paused-queue-order.test.tsx \
          src/app/session/hooks/use-prompt-actions/queue-release.test.tsx \
          src/store/composer-queue.test.ts \
          src/app/chat/composer/queue-slot.test.tsx \
          src/app/chat/composer/queue-hold.test.ts \
          src/app/chat/composer/hooks/use-composer-queue.test.tsx \
          src/app/chat/composer/hooks/use-composer-submit.test.tsx \
          src/store/composer-queue-windows.test.ts \
          src/app/session/hooks/use-background-queue-drain.test.tsx \
          src/components/assistant-ui/clarify/clarify-set-form.test.tsx
        # ./patches/desktop-rewind-keeps-jobs.patch: no rewind sends a kill,
        # Stop does.
        node node_modules/vitest/vitest.mjs run --project ui \
          src/store/rewind-keeps-background.test.ts \
          src/store/composer-status.test.ts \
          src/store/composer-status-durable.test.ts \
          src/app/session/hooks/use-prompt-actions/index.background-interrupt.test.tsx
        # ./patches/desktop-links-external.patch's guest-click rule. Setting
        # HERMES_PYTHON skips the project's interpreter lookup (unused here).
        HERMES_PYTHON=false node node_modules/vitest/vitest.mjs run --project electron \
          electron/preview-guest-links-external.test.ts \
          electron/json-revalidation.test.ts

        # validate staged node-pty native binary is present.
        STAGED_PTY_NODE="./dist/node_modules/node-pty/build/Release/pty.node"

        if [ ! -f "$STAGED_PTY_NODE" ]; then
          echo "FATAL: Missing staged node-pty native binary at $STAGED_PTY_NODE"
          echo "node-pty must be compiled natively"
          exit 1
        fi

      popd

      runHook postCheck
    '';

    installPhase = ''
      runHook preInstall
      mkdir -p $out
      # The shared product contains renderer, main/preload, and native deps.
      cp -rn apps/desktop/dist $out/

      cp ${installStampFile} $out/install-stamp.json

      cp -n apps/desktop/package.json $out/
      runHook postInstall
    '';
  };
in

# Electron wrapper: nixpkgs' electron binary pointed at the renderer dir.
stdenv.mkDerivation {
  pname = "hermes-desktop";
  inherit (renderer) version;

  dontUnpack = true;
  dontBuild = true;

  nativeBuildInputs = [
    makeWrapper
    python3
  ];

  installPhase = ''
    runHook preInstall

    # Symlinks, not a copy. A copy leaves ${renderer} out of the runtime
    # closure, so the installer ISO never staged it and every install
    # that touched this wrapper rebuilt the whole Electron renderer: 771
    # npm fetches, node-gyp, a second nodejs (2026-09). Referenced, the
    # renderer is staged and a wrapper change costs one second. Only the
    # main-process bundles (dist/electron-*.mjs) are real files ($out patched in).
    mkdir -p $out/share/hermes-desktop/dist $out/bin
    for f in ${renderer}/*; do
      [ "$(basename "$f")" = dist ] || ln -s "$f" $out/share/hermes-desktop/
    done
    # Standard nixpkgs pattern for electron-builder apps: patch process.resourcesPath
    # to point to the app's directory. In Nix, unpackaged electron defaults this
    # to the electron distribution's resources path, breaking extraResources lookups.
    # esbuild code-splitting moves main-process code out of the electron-main.mjs
    # entry stub into dist/electron-chunk-*.mjs (v1.0). Node resolves a symlinked
    # ES module by its realpath and its relative imports from there, so every
    # dist/electron-*.mjs (the entry and all its chunks, < 1 MB) is a real file
    # here, patched where it holds process.resourcesPath; everything else stays a
    # link. Fail closed if no bundle holds it.
    patched=0
    for f in ${renderer}/dist/*; do
      n=$(basename "$f")
      case "$n" in
        electron-*.mjs)
          cp "$f" $out/share/hermes-desktop/dist/
          chmod u+w $out/share/hermes-desktop/dist/$n
          if grep -Fq "process.resourcesPath" "$f"; then
            substituteInPlace $out/share/hermes-desktop/dist/$n \
              --replace-fail "process.resourcesPath" "'$out/share/hermes-desktop'"
            patched=$((patched + 1))
          fi
          ;;
        *) ln -s "$f" $out/share/hermes-desktop/dist/ ;;
      esac
    done
    if [ "$patched" -eq 0 ]; then
      echo "ERROR: process.resourcesPath not found in any dist/electron-*.mjs file" >&2
      exit 1
    fi

    # Wrap the nixpkgs electron binary to launch our app.
    makeWrapper ${lib.getExe electron} $out/bin/hermes-desktop \
      ${lib.escapeShellArgs wrapperArgs}

    # XDG launcher entry
    mkdir -p $out/share/applications $out/share/icons/hicolor/1024x1024/apps
    install -m 0644 ${generatedIcons}/apps/desktop/assets/icon.png \
      $out/share/icons/hicolor/1024x1024/apps/hermes.png
    export PYTHONPATH=$(mktemp -d)
    cp ${hermesSrc}/hermes_cli/linux_desktop_entry.py "$PYTHONPATH/linux_desktop_entry.py"
    export DESKTOP_EXEC="$out/bin/hermes-desktop"
    export DESKTOP_ICON="$out/share/icons/hicolor/1024x1024/apps/hermes.png"
    entry_name=$(python3 -c 'from linux_desktop_entry import DESKTOP_ENTRY_NAME; print(DESKTOP_ENTRY_NAME)')
    python3 -c 'import os; from linux_desktop_entry import render_desktop_entry; print(render_desktop_entry(os.environ["DESKTOP_EXEC"], os.environ["DESKTOP_ICON"]))' > "$out/share/applications/$entry_name"
    runHook postInstall
  '';

  passthru = {
    inherit (renderer.passthru) packageJsonPath;
  };

  meta = with lib; {
    description = "Native Electron desktop shell for Hermes Agent";
    homepage = "https://github.com/NousResearch/hermes-agent";
    license = licenses.mit;
    platforms = platforms.unix;
    mainProgram = "hermes-desktop";
  };
}
