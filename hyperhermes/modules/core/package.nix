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
  inherit (import ./package-patches.nix) hermesWheelPatches;
  patchHermesWheel = _final: prev: {
    hermes-agent = prev.hermes-agent.overrideAttrs (old: {
      nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ hermesPkgs.patchutils ];
      postPatch =
        (old.postPatch or "")
        + lib.concatMapStrings (p: ''
          # (patch refuses the bare header left of a patch that only changes tests)
          if filterdiff -p1 -x 'tests/*' ${p} | grep -qE '^(diff --git|--- )'; then
            filterdiff -p1 -x 'tests/*' ${p} | patch -p1 -F0
          fi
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
  # The WhatsApp bridge (Node/Baileys) with its npm deps, ready to run:
  # upstream's package ships neither (its code root is the sealed venv, so
  # the adapter found no scripts/whatsapp-bridge and kept spawning the
  # bridge an older version had mirrored into HERMES_HOME; one without
  # /auth-proof, which the v1 adapter requires). Installed from the
  # bridge's own lockfile with the node the package runs; the stamp
  # (the adapter's `.hermes-pkg-hash`: first 16 hex of package.json's
  # sha256) tells the adapter the deps match, so it runs this read-only
  # tree in place and never npm-installs (patch
  # hermes-whatsapp-packaged-bridge.patch). A customised bridge in
  # ~/.hermes/scripts/whatsapp-bridge is ignored now (upstream overwrote
  # that mirror anyway); point `whatsapp.bridge_script` in config at it.
  whatsappBridgeSrc = "${hermes-agent}/scripts/whatsapp-bridge";
  whatsappBridgeDeps = hermesPkgs.importNpmLock.buildNodeModules {
    npmRoot = whatsappBridgeSrc;
    nodejs = hermesPkgs.nodejs_26;
    derivationArgs = {
      pname = "hermes-whatsapp-bridge-node-modules";
      postInstall = ''
        printf %s ${
          builtins.substring 0 16 (builtins.hashFile "sha256" "${whatsappBridgeSrc}/package.json")
        } > $out/node_modules/.hermes-pkg-hash
      '';
    };
  };
  whatsappBridge = hermesPkgs.runCommand "hermes-whatsapp-bridge" { } ''
    cp -r ${whatsappBridgeSrc} $out
    chmod -R u+w $out
    rm -rf $out/node_modules
    ln -s ${whatsappBridgeDeps}/node_modules $out/node_modules
  '';
in
# The node fix: ../../pkgs/hermes-agent-node.nix.
(import ../../pkgs/hermes-agent-node.nix hermesPkgs hermesUpstream.packages.default).overrideAttrs (old: {
  postInstall = (old.postInstall or "") + ''
    ln -sfn ${patchedPlugins} $out/share/hermes-agent/plugins
    mkdir -p $out/share/hermes-agent/scripts
    ln -sfn ${whatsappBridge} $out/share/hermes-agent/scripts/whatsapp-bridge
  '';
  passthru = (old.passthru or { }) // {
    inherit whatsappBridge;
  };
})
