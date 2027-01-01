/*
  Daily copy of the infra agent's own state on another machine: its
  HERMES_HOME in the infra-space container and its home (/home/infra there),
  as tree `infra-space` of ../slot-backup (its own repo on nas, ssh key and
  passphrase: generator slot-backup-infra-space; unit
  borgbackup-job-slot-infra-space; rate and CPU limits, resume and alerts are
  the slots'). Imported where the agent runs (som), next to ../slot-backup.

  Both directories come from one ZFS snapshot, so every SQLite database goes
  in with the -wal of the same moment, and nothing is copied on this disk
  first (../hermes-agents-backup dumps its agents' databases; state.db here
  has several GB).

  Left out, by name; anything new is in by itself:
    - caches, toolchains, package and build directories, test leftovers, logs;
    - scratch, with the clones in it and commits made only there, but for the
      notes at its top (*.md): what an interrupted job goes on from;
    - the big checkouts. Commits that exist nowhere else are in all the same:
      ~/hyperconfig has those of every hyperconfig-* workspace (jj records an
      edit there at the next jj command in it, so one made after the last is
      lost), and the .git of each other clone outside scratch is kept (in
      ~/.*-test only of the clones directly in it, without edits never
      committed);
    - directories named priv or private right below a workspace project: their
      owner wants them on this machine only.
  Secrets: the pinned .env files hold clan vars and are written at every
  start: out. What the agent got while working (auth.json, tokens of its
  tools, the chats) is in, as ../hermes-agents-backup has it for the others;
  the repo is encrypted on this side. ~/.config/age/identities is sealed to
  this machine's TPM and worth nothing elsewhere. The saved logins
  (/var/lib/private/hermes-vault) are in no agent's backup, this one's
  neither.

  Restore, as root on som (bash; root's login shell is fish). `borg-job-slot-
  infra-space` is borg with the repo, key and passphrase of the job.
  - Single files, while the agent runs. Written by the agent's own user in
    the container, never by root here: the agent can put a link in the way.
      borg-job-slot-infra-space list
      borg-job-slot-infra-space export-tar ::<archive> - agent/skills home/decisions |
        systemd-run -M infra-space -q --wait --pipe --uid=infra /run/current-system/sw/bin/sh -c \
          'PATH=/run/current-system/sw/bin; umask 077; mkdir ~/restored && tar -C ~/restored -x'
    and there copy back what is wanted. No database this way: the running
    agent has it open.
  - Everything. Two levels ($T/x): extract gives x the archive's own mode, and
    setuid files of the guest's root are this host's.
      H=/var/lib/nixos-containers/infra-space/var/lib/hermes/infra
      systemctl stop container@infra-space
      T=$(mktemp -d /var/lib/restore.XXXXXX); mkdir "$T/x"; cd "$T/x"
      borg-job-slot-infra-space extract --numeric-ids ::<archive>
      chattr -R -i $H/home       # the pins, where the old one still exists
      mv $H/home $H/home.old     # the same
      mv -T "$T/x/agent" $H/home   # -T: fails while the old one is there
      cd /var/lib/infra-space; umount home   # bound to itself, ../spaces/host.nix
      mv home home.old; mv -T "$T/x/home" home
      systemctl start container@infra-space
    The container writes config.yaml, .env and the other pins again. A
    database comes with its -wal: move both or neither. Then, in the
    container: `sqlite3 state.db 'PRAGMA integrity_check'`, and for each
    workspace that is needed `jj workspace forget <name>` and
    `jj workspace add` in ~/hyperconfig. Delete $T and the .old directories
    at the end.
  Soon: a lost directory fails the job, but once the container has made a new,
  nearly empty one, the runs go on and the good copies end after 4 weeks.
  The host itself lost: deploy it first (the container and its keys come from
  the configuration and the vars), then the same. A new TPM needs a new age
  identity (./default.nix).
  Test: ../slot-backup/test.nix, these patterns and steps (without a
  container, so without its pins).
*/
_:
let
  # below a directory: the directory itself is not even read ("!")
  drop = dir: map (p: "! sh:${dir}/${p}");
in
{
  services.container-slots.storage.backup.trees.infra-space = {
    paths = {
      agent = "/var/lib/nixos-containers/infra-space/var/lib/hermes/infra/home";
      home = "/var/lib/infra-space/home";
    };
    # the first match wins
    patterns = [
      "- sh:agent/.env"
      "- sh:agent/.op.env"
      "- sh:agent/.disk_reserve"
      "- sh:**/*.sock"
      # rebuilt from the -wal
      "- sh:**/*.db-shm"
      "+ sh:agent/cache/scratch/*.md"
    ]
    ++ drop "agent" [
      "cache/scratch/*"
      "cache/uv"
      "cache/platformio"
      "cache/browser-use"
      "cache/partials"
      "*_cache"
      "browser_screenshots"
      "logs"
      "lsp"
      "tools"
    ]
    ++ drop "home/hermes/workspace" [
      "*/priv"
      "*/private"
    ]
    ++ drop "home" [
      "hyperconfig-*"
      ".cache"
      ".config/chromium*"
      ".platformio"
      ".rustup"
      ".konan"
      ".m2"
      ".npm"
      ".bun"
      "go"
      "**/__pycache__"
      "**/node_modules"
      "**/.venv"
      "**/pytest-of-*"
      "**/.esphome"
    ]
    # Trees of finished tests: clones of the same few repositories.
    ++ [ "+ sh:home/.*-test/*/.git" ]
    ++ drop "home" [
      ".*-test/*/*"
      # worktrees of .hermes-v1/src, whose .git has their commits
      ".hermes-v1/base-prov"
      ".hermes-v1/base-vault"
      ".hermes-v1/desk-old"
      ".hermes-v1/integ"
      ".hermes-v1/port"
      ".hermes-v1/stack"
      ".hermes-v1/try"
      ".hermes-v1/w-deleg"
      ".hermes-v1/w-desk"
      ".hermes-v1/w-misc"
      ".hermes-v1/w-prov"
      ".hermes-v1/w-vault"
    ]
    # The watch firmware: a worktree per feature, all of PebbleOS/.git. Its
    # submodules are upstream's, at the commits the worktrees name.
    ++ drop "home/hermes/workspace/pebble" [
      "PebbleOS/.git/modules"
      "PebbleOS/.git/worktrees/*/modules"
      "*/third_party"
      "*/build"
      "*/build-*"
      "ccache"
      "out"
      "state"
      "apps-home"
      "apps-venv"
    ];
  };
}
