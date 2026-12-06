# The hermes package the agents run: upstream's, with the wheel patches
# in ./patches. The default of services.hyperhermes.package.
#
# hermes patches cannot ride an overrideAttrs: upstream seals the venv
# from a source filter rooted in its own nix/ directory, and the built
# package only symlinks into that venv. So the package is built again
# through upstream's own nix/packages.nix, with upstream's own inputs. The
# hermes-agent nixpkgs input follows this flake's, so the deps are the
# same store paths; only the hermes-agent wheel and the venv rebuild.
#
# Not from a patched copy of the source (pkgs.applyPatches): importing
# nix/packages.nix from it would be import-from-derivation. Instead the
# uv2nix input that packages.nix receives gets one more overlay that
# patches the hermes-agent wheel. The wheel source drops tests/, so
# filterdiff drops the test hunks. Fuzz 0: a hunk whose context moved in
# a hermes bump fails the build instead of landing somewhere else.
#
# Bundled plugins (plugins/, e.g. the dashboard's OIDC login) do not load
# from the wheel: the wrapper points HERMES_BUNDLED_PLUGINS at
# share/hermes-agent/plugins, a link to the unpatched source tree. The
# package's link is replaced by a copy with the patches' plugins/ hunks.
{
  lib,
  system,
  hermes-agent,
}:
let
  hermesInputs = hermes-agent.inputs;
  hermesPkgs = hermesInputs.nixpkgs.legacyPackages.${system};
  hermesWheelPatches = [
    ./patches/hermes-gateway-restart-foreign-unit.patch
    ./patches/hermes-gateway-no-home-shutdown-broadcast.patch
    ./patches/hermes-hosted-ocr-url.patch
    ./patches/hermes-dashboard-oidc-allowed-groups.patch
    ./patches/hermes-vault-generate-password.patch
    ./patches/hermes-anthropic-env-base-url.patch
    ./patches/hermes-vision-every-model.patch
    ./patches/hermes-dashboard-resume-after-restart.patch
    # After the dashboard resume patch: it extends that patch's startup
    # resume and shutdown drain.
    ./patches/hermes-subagents-resume-after-restart.patch
    ./patches/hermes-openrouter-all-models.patch
    ./patches/hermes-busy-message-yields-command.patch
    ./patches/hermes-gateway-managed-unit-only.patch
    ./patches/hermes-subagent-process-notice-stays-in-child.patch
    ./patches/hermes-no-sudo-prompt.patch
    ./patches/hermes-delegate-reject-at-capacity.patch
    ./patches/hermes-delegate-collapse-duplicate-tasks.patch
    ./patches/hermes-memory-background-consolidation.patch
    ./patches/hermes-openrouter-exclude-native.patch
    # After the subagents resume patch and the duplicate collapse: it extends
    # both (re-dispatch from every turn, no copies of resuming subagents).
    ./patches/hermes-subagents-resume-every-turn.patch
    # After the exclude-native patch: extends its catalog filter lines.
    ./patches/hermes-openrouter-no-batch.patch
    # After the generate-password patch (its login classify sits in the
    # code these move), in this order: upstream #126889, #136981, then
    # hyperhermes' frames on the Camofox page backend.
    ./patches/hermes-vault-payment-consent-needs-card.patch
    ./patches/hermes-vault-payment-iframe-fill.patch
    ./patches/hermes-vault-payment-iframe-page-backend.patch
    # After the three vault-payment patches: isolated world and two-phase
    # writes for every fill script they and upstream send.
    ./patches/hermes-vault-fill-isolated-world.patch
    # After the isolated-world patch: Dave's rule, cards and addresses fill
    # on any site after a per-fill confirmation; logins stay origin-bound.
    ./patches/hermes-vault-payment-any-site.patch
    # The vault through the host's vault broker (vault-broker.nix): the
    # agent's uid cannot read it.
    ./patches/hermes-vault-broker-client.patch
    # After the any-site patch: an unanswered card or address confirmation
    # tells the agent how to ask again instead of reading as a refusal.
    ./patches/hermes-vault-payment-confirm-unanswered.patch
    # After it: card fields by many signals and by group, any web card
    # frame embedded directly in the page, agent-named fields (`fields`),
    # and a refusal listing what was found instead of "do not retry".
    ./patches/hermes-vault-card-fields-generic.patch
    # After it: only high-entropy vault values (card numbers, passwords and
    # tokens of 8+) enter the substring scrub; a scrubbed CVC, expiry or
    # postcode was an oracle that revealed the value.
    ./patches/hermes-vault-redaction-no-oracle.patch
    # Last: extends the resume patches' shutdown drain, startup resume and
    # per-turn notes, and the busy-yield and notice patches' registry code.
    ./patches/hermes-background-jobs-survive-restart.patch
    # A delegated child's own local shell (snapshot seeded from the parent's).
    ./patches/hermes-subagent-own-shell.patch
    # After the env-base-url patch (uses its anthropic_env_base_url): an
    # auxiliary call (compaction's main-model fallback, the auto route)
    # reaches the TeamClaude gateway the credential is paired with.
    ./patches/hermes-aux-anthropic-env-gateway.patch
    # A message from another agent into a chat session
    # (./agent-notify.nix); extends the resume patches' startup hook.
    ./patches/hermes-agent-notify.patch
    # The history page answers If-None-Match with 304 (an unchanged open
    # chat is revalidated, not re-downloaded, on every sessions tick).
    # Order-free: touches only sessions.py's messages route.
    ./patches/hermes-dashboard-messages-etag.patch
    # `lazy: true` MCP servers start on first use instead of at every
    # startup (mcp 2.x reports an absent ttlMs as 0 = expired cache).
    # Order-free: touches only mcp_tool.py's list pagination.
    ./patches/hermes-mcp-lazy-absent-ttl.patch
    # Chat uploads up to 1 GiB (streamed, spooled to disk), the upload route
    # on every surface and staged receipts on the TUI gateway's file.attach.
    # After the resume/notify patches (shares web_server.py, methods_prompt.py).
    ./patches/hermes-chat-upload-1g.patch
    # On-demand dashboards exit once idle (dashboard.idle_exit_seconds,
    # ./agents.nix). Order-free: web_server.py's uvicorn builder and
    # post-bind arming, web_server_idle_exit.py, a config default.
    ./patches/hermes-dashboard-idle-exit.patch
    # web_extract's optional `country` for backends that support it (the
    # local-extract plugin with a residential proxy, ../browser/web-extract).
    # Order-free: web_tools.py, web_tools_extract.py, code_execution_tool.py.
    ./patches/hermes-web-extract-country.patch
    # The backend's own resumes (startup, hermes-notify) use the Desktop
    # app's deferred resume, so a long session's lineage is not refused;
    # failed startup resumes are retried. After the resume and notify
    # patches (session_auto_continue.py, agent_notify.py).
    ./patches/hermes-resume-long-sessions.patch
  ];
  patchHermesWheel = _final: prev: {
    hermes-agent = prev.hermes-agent.overrideAttrs (old: {
      nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ hermesPkgs.patchutils ];
      postPatch =
        (old.postPatch or "")
        + lib.concatMapStrings (p: ''
          filterdiff -p1 -x 'tests/*' ${p} | patch -p1 -F0
        '') hermesWheelPatches;
    });
  };
  uv2nixPatched = lib.recursiveUpdate hermesInputs.uv2nix {
    lib.workspace.loadWorkspace =
      args:
      let
        workspace = hermesInputs.uv2nix.lib.workspace.loadWorkspace args;
      in
      workspace
      // {
        mkPyprojectOverlay =
          overlayArgs: lib.composeExtensions (workspace.mkPyprojectOverlay overlayArgs) patchHermesWheel;
      };
  };

  hermesUpstream =
    (import "${hermes-agent}/nix/packages.nix" {
      # rev = null: no HERMES_REVISION, so the wrapper does not change with
      # the consumer's revision. Upstream reads `inputs.self.rev or null`.
      inputs = hermesInputs // {
        self = { };
        uv2nix = uv2nixPatched;
      };
    }).perSystem
      {
        pkgs = hermesPkgs;
        inherit lib;
        inputs'.npm-lockfile-fix.packages.default =
          hermesInputs.npm-lockfile-fix.packages.${system}.default;
      };
  patchedPlugins =
    hermesPkgs.runCommand "hermes-agent-plugins-patched"
      {
        nativeBuildInputs = [ hermesPkgs.patchutils ];
      }
      (
        ''
          cp -r ${hermes-agent}/plugins $out
          chmod -R u+w $out
          cd $out
        ''
        + lib.concatMapStrings (p: ''
          filterdiff -p1 -i 'plugins/*' ${p} | patch -p2 -F0
        '') hermesWheelPatches
      );
in
# The node fix: ../../pkgs/hermes-agent-node.nix.
(import ../../pkgs/hermes-agent-node.nix hermesPkgs hermesUpstream.packages.default).overrideAttrs (old: {
  postInstall = (old.postInstall or "") + ''
    ln -sfn ${patchedPlugins} $out/share/hermes-agent/plugins
  '';
})
