{
  config,
  pkgs,
  inputs,
  ...
}:
# jj workspace support for herdr via the community herdr-jj plugin
# (OliverGilan/herdr-jj, MIT): create/open/remove/inspect jj workspaces as
# herdr spaces, jj change + status tokens for the spaces sidebar. Upstream
# herdr has no jj support (herdrdev/herdr discussion #480); this plugin is
# the community implementation for it.
#
# herdr plugins are normally `herdr plugin install <gh>` at runtime (cargo
# build on the user's machine). Instead the plugin binary is built by nix and
# exposed as a plugin directory (manifest + ./target/release/herdr-jj layout
# the manifest's relative commands expect); the wrapper below registers it
# idempotently with `herdr plugin link` on every launch — offline the link
# writes the plugin registry directly, with a running server it updates live.
let
  sys = pkgs.stdenv.hostPlatform.system;
  # llm-agents' herdr with timeouts for slow links (./herdr-package.nix).
  herdr = import ./herdr-package.nix { inherit pkgs inputs; };

  herdr-jj = pkgs.rustPlatform.buildRustPackage {
    pname = "herdr-jj";
    version = "0.1.0-unstable-2026-10-12";
    src = pkgs.fetchFromGitHub {
      owner = "OliverGilan";
      repo = "herdr-jj";
      rev = "b69e5e90d62ac2cee9773d4dbff04d6f1d67b580";
      hash = "sha256-6uZvcYZVRXs1IgL8glOSs14DNkiyLQVWWujPXc9ElUg=";
    };
    cargoHash = "sha256-0Yp58X/ldgJdA/CpTzH8CGk0HnvE4toPRMSwD4VJ+20=";
    # Tests build real temp jj repos and a fake herdr executable; they need
    # jj on PATH and PTY access — not sandbox material (upstream herdr's
    # package sets doCheck = false for the same reason).
    doCheck = false;
  };

  # Plugin directory in the layout herdr-plugin.toml expects. The [[build]]
  # step (cargo build --release) is stripped: the binary is prebuilt above
  # and the store checkout is read-only anyway.
  herdr-jj-plugin = pkgs.runCommand "herdr-jj-plugin" { } ''
    mkdir -p $out/target/release
    ln -s ${herdr-jj}/bin/herdr-jj $out/target/release/herdr-jj
    sed '/^\[\[build\]\]/,/^$/d' ${herdr-jj.src}/herdr-plugin.toml > $out/herdr-plugin.toml
  '';

  # Seeded once: the plugin's actions only become reachable through the
  # keybindings the herdr-jj README tells you to add, and the sidebar rows
  # need its $jj_change/$jj_status tokens. config.toml stays user-owned —
  # never overwritten if it exists.
  seedConfig = pkgs.writeText "herdr-config-seed.toml" ''
    [[keys.command]]
    key = "prefix+shift+a"
    type = "plugin_action"
    command = "olivergilan.herdr-jj.create"
    description = "new JJ workspace"

    [[keys.command]]
    key = "prefix+a"
    type = "plugin_action"
    command = "olivergilan.herdr-jj.open"
    description = "open JJ workspace"

    [[keys.command]]
    key = "prefix+d"
    type = "plugin_action"
    command = "olivergilan.herdr-jj.remove"
    description = "remove JJ workspace"

    [ui.sidebar.spaces]
    rows = [
      ["state_icon", "workspace"],
      ["$jj_change", "$jj_status"],
    ]
  '';

  # Agent resume after a server restart: on only on the spaces' guests,
  # where restored omp panes run `omp-resume` (./herdr-package.nix,
  # ./herdr-omp-resume, `hyper.ompResume.resumeAgents`); off on the
  # desktops, where herdr would resume other agents as bare binaries
  # outside their wrappers (sbox). Pinned on every launch; the rest of
  # config.toml stays user-owned.
  pinConfigBin = pkgs.writers.writePython3Bin "herdr-pin-config" {
    libraries = [ pkgs.python3Packages.tomlkit ];
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./herdr-pin-config.py);
  # Its test at build: the keys are set with comments kept, and a second run
  # (every launch) leaves the file alone (same inode: not rewritten).
  pinConfig = pkgs.runCommand "herdr-pin-config-tested" { } ''
    p=$TMPDIR/config.toml
    printf '# mine\n[session]\n# keep me\nresume_agents_on_restore = false\n' > $p
    run() { HERDR_CONFIG_PATH=$p ${pinConfigBin}/bin/herdr-pin-config "$@"; }
    run --resume-agents true --startup-delay-ms 4000
    grep -qx '# mine' $p
    grep -qx '# keep me' $p
    grep -qx 'resume_agents_on_restore = true' $p
    grep -qx 'startup_per_agent_delay_ms = 4000' $p
    cp $p $TMPDIR/before; ino=$(stat -c %i $p)
    run --resume-agents true --startup-delay-ms 4000
    cmp $p $TMPDIR/before
    [ "$(stat -c %i $p)" = "$ino" ]
    # 1 is not true, 4000 written as a string is not 4000: rewritten
    printf '[session]\nresume_agents_on_restore = 1\nstartup_per_agent_delay_ms = "4000"\n' > $p
    run --resume-agents true --startup-delay-ms 4000
    grep -qx 'resume_agents_on_restore = true' $p
    grep -qx 'startup_per_agent_delay_ms = 4000' $p
    ln -s ${pinConfigBin} $out
  '';
  resume = config.hyper.ompResume;
  pinArgs =
    if resume.resumeAgents then
      "--resume-agents true --startup-delay-ms ${toString resume.startupDelayMs}"
    else
      "--resume-agents false";
in
{
  # omp-resume, which herdr's restored omp panes run
  imports = [ ./herdr-omp-resume ];

  environment.systemPackages = [
    (inputs.wrappers.lib.wrapPackage {
      inherit pkgs;
      package = herdr;
      preHook = ''
        if [ ! -e "$HOME/.config/herdr/config.toml" ]; then
          mkdir -p "$HOME/.config/herdr"
          cp ${seedConfig} "$HOME/.config/herdr/config.toml"
          chmod u+w "$HOME/.config/herdr/config.toml"
        fi
        ${pinConfig}/bin/herdr-pin-config ${pinArgs}
        # Idempotent: link replaces any previous registry entry for the same
        # plugin id, so a store-path change after a rebuild re-registers.
        ${herdr}/bin/herdr plugin link ${herdr-jj-plugin} >/dev/null || true
      '';
    })
  ];
}
