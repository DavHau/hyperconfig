# sbox: the bubblewrap sandbox for agent harnesses (afk/omp, claude) and
# direnv on Dave's machines. Persisted dirs, key-file binds (one per
# provider key module, guarded by `generators ? <gen>`) and the host ports
# bridged into the sandbox's netns.
{
  inputs,
  config,
  lib,
  ...
}: {
  imports = [
    inputs.sbox.nixosModules.default
    ./sbox-omp-worktrees.nix
  ];
  # binds are --bind-try: a missing ~/.agents/skills would be skipped and
  # the sandbox's copy lost with the session, so every user manager makes
  # it (joy and fresh users have no spaces relink unit doing so). Runs
  # when the user manager starts: after the first deploy, at the next
  # login or reboot.
  systemd.user.tmpfiles.rules = [ "d %h/.agents/skills 0755 - - -" ];
  programs.direnv.sandbox.enable = true;
  programs.sbox = {
    enable = true;
    allowParent = "off";
    # Bridge host-side omp services into the isolated sandbox netns (default
    # network=isolated uses slirp4netns with --disable-host-loopback, so the
    # sandbox's 127.0.0.1 is NOT the host's). Without this, llama-swap discovery
    # can't reach its host listener.
    allowedTCPPorts =
      lib.optional (config.services.llama-swap.enable or false) config.services.llama-swap.port;
    persist = [
      "$HOME/.claude"
      "$HOME/.pi/agent/sessions"
    ];
    bind = {
      "$HOME/.pi/agent/auth.json" = {};
      "$HOME/.pi/agent/settings.json" = {};
      "$HOME/.omp/agent" = {};
      # Named-profile harnesses keep their own state — including agent.db with
      # the OAuth logins — under .omp/profiles/<name>/agent, NOT .omp/agent.
      # Without these binds every sbox launch starts logged out.
      "$HOME/.omp/profiles/oml/agent" = {};
      # afk (afk.nix) runs under OMP_PROFILE=afk; it is the only omp harness
      # on dave's machines since the pi.nix / pi-superpowers.nix wrappers went.
      "$HOME/.omp/profiles/afk/agent" = {};
      # The user's own Agent Skills (omp/afk, pi and the spaces relink unit
      # all use it; ./afk.nix header): without this bind a sandboxed agent
      # sees none of them and a skill it writes there dies with the
      # session. Read-write, as the afk profile above already is (its
      # rules/ and extensions/ reach every later session too).
      "$HOME/.agents/skills" = {};
      "$HOME/.local/share/zoxide" = {};
      "$HOME/.claude/.credentials.json" = {};
      "$HOME/.claude.json" = {};
      # VSCode state/config (caches, workspaces, settings, etc.)
      "$HOME/.config/Code" = {};
      "$HOME/synced/projects" = {};
      "$HOME/projects" = {};
      # Bulk data: grmpf's zroot/root/nobackup/bigfiles dataset. Literal
      # path, not $HOME: the dataset is grmpf's (see machines/*/disko.nix) and
      # binds are --bind-try, so on hosts/users without it this is a no-op.
      "/home/grmpf/bigfiles" = {};
      # cctl: DB + notify.sock (rw) for the in-sandbox agent hooks. The host
      # tmux socket dir is intentionally NOT bound: sbox gives /tmp its own
      # tmpfs, so a tmux server started inside a sandbox stays private to that
      # sandbox rather than joining (and exposing) the host's tmux server.
      "$HOME/.config/cctl" = {};
    };
    bindReadOnly = {
      "$HOME/.pi/agent/skills" = {};
      "$HOME/.pi/agent/extensions" = {};
      "$HOME/.pi/agent/models.json" = {};
      "$HOME/.pi/agent/AGENTS.md" = {};
      "$HOME/.ssh/id_ed25519_github1".to = "$HOME/.ssh/id_ed25519";
      "$HOME/.ssh/id_ed25519_github1.pub".to = "$HOME/.ssh/id_ed25519.pub";
      # VSCode extensions (nix-managed) and CLI
      "$HOME/.vscode" = {};
      # GPU (Vulkan/GL) inside the sandbox: /dev/dri is already there, but
      # Mesa (RADV, radeonsi) finds the device through sysfs (drmGetDevices
      # reads /sys/dev/char/<maj:min> -> /sys/devices/...) and, without it,
      # silently falls back to llvmpipe (som's iGPU looked absent to
      # dave-hermes' omd2 agent). Read-only; sysfs only describes devices
      # the sandbox can already open.
      "/sys/dev/char" = {};
      "/sys/devices" = {};
    } // lib.optionalAttrs (config ? hyper && config.hyper ? providerKeyPaths) (
      # Provider keys: omp/afk resolve them INSIDE the sandbox by running
      # `<name>-api-key` (./provider-keys.nix), which reads the var file
      # and, for per-user keys (p0), the caller's copy first. None lives
      # under $HOME, so bind all; --bind-try skips whichever is absent
      # (a copy exists only for that key's `users`). Guarded: joy, bam,
      # nas, edi and cm-pi import this file without provider-keys.nix.
      lib.genAttrs (config.hyper.providerKeyPaths "$USER") (_: {})
    );
  };
}
