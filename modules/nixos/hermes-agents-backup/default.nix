/*
  Nightly off-host backup of som's hermes agents to nas, through the
  clan `dave-backup` borgbackup instance (som is a client there:
  ../../flake-parts/nixosConfigurations.nix; repo
  nas:/pool11/enc/clan-backup/som, unit borgbackup-job-nas).

  What goes in (clan.core.state folders; the job backs up their union):
  - every agent's home /home/<agent> (code, notes, results; entity
    storage keeps it small). ~/scratch and the binds from it (~/.cache,
    containers, sbox state) stay out: another filesystem for
    --one-file-system, and excluded by the patterns as well (the explicit
    excludes hold even if one is a plain directory), except
  - /home/dave-hermes/scratch/omd2/gamedata: original game data from an
    external source, not rebuildable.
  - every agent's HERMES_HOME (memories, skills, sessions, cron, config)
    minus caches, logs, downloaded tools and the live SQLite files. The
    databases go in as consistent copies instead: before each run
    hermes-state-dump.service runs ./state-dump.py once per agent AS THAT
    AGENT (its tree, its uid: root never opens agent-written files),
    writing /var/lib/hermes-backup/<agent>/<path>.

  The clan module runs the pre-backup command as root in the job's
  ExecStartPre; it only starts the dump unit and waits for it, and a
  failed dump (a stray non-SQLite *.db, a lock held over 60 s) does NOT
  fail the job, so one agent can't stop everyone's backup: the run goes
  on with that agent's other files and hermes-state-dump-failed fails
  instead (failed-unit alert). 04:30: after the nightly bump (01:30) and
  the 02:30 / weekend 03:30 security jobs, before the users' day.

  Restore (on som as root; bash, root's login shell is fish):
  - Repo: BORG_REPO=borg@nas.d:. (nas's authorized_keys command pins
    it to /pool11/enc/clan-backup/som behind enc-guard: the enc dataset
    must be unlocked). `borg-job-nas` (in the system PATH)
    is borg with the job's env: BORG_RSH uses the ssh key of clan var
    generator `borgbackup`, file `borgbackup.ssh`, and BORG_PASSCOMMAND
    cats file `borgbackup.repokey` of the same generator (both under
    /run/secrets/per-machine/som/borgbackup/). The passcommand is a bare
    `cat`: under systemd-run set PATH=/run/current-system/sw/bin.
  - Archives are som-nas-<start, som local time>; one ending in
    `.failed` is from an aborted run, pick another:
      borg-job-nas list --last 5
      borg-job-nas list ::<archive> var/lib/hermes/<agent> | head
  - One agent without touching the live one: extract into a fresh dir
    (paths are stored without the leading /), compare, then copy back
    only what is wanted, as that agent:
      T=$(mktemp -d /var/tmp/restore.XXXXXX); cd "$T"
      borg-job-nas extract ::<archive> home/<agent> \
        var/lib/hermes/<agent>/state/.hermes      # or .../<agent>/home
    The databases come from var/lib/hermes-backup/<agent>/dump/ (the
    live *.db are excluded). Put one back through SQLite, never with
    cp or mv: another process may hold the live one open, and its -wal
    belongs to the old file (cp gave a malformed database, or the old
    rows again). As root, A=<agent>, H=<its HERMES_HOME>:
    1. Stop what opens it, sockets first, then their open connections
       (each starts the dashboard again as long as it runs):
         systemctl stop "hermes-*-fwd-$A.socket"
         systemctl stop "hermes-*-fwd-$A@*.service"
         systemctl stop hermes-dashboard-pending-$A \
           hermes-dashboard-$A hermes-agent-$A
    2. Give the agent the copy ($T is root's), then work as the agent
       in a shell with sqlite3:
         install -m 600 -o $A <copy> $H/restore-copy.db
         runuser -u $A -- nix-shell -p sqlite
         cd <HERMES_HOME>
    3. Look at the copy, keep the live one, put the copy back. The file:
       URI matters: without it a mistyped name is created, and the store
       is emptied with exit 0. Go on only if the first says ok and a
       plausible count:
         sqlite3 "file:$PWD/restore-copy.db?mode=ro" \
           'PRAGMA integrity_check; SELECT count(*) FROM messages'
         sqlite3 state.db ".backup 'before-$(date +%s).db'"
         sqlite3 -cmd '.timeout 60000' state.db \
           ".restore 'file:$PWD/restore-copy.db?mode=ro'"
    4. Only if the live file is damaged and 3 refuses it: stop the
       agent's running commands too, as root:
         systemctl --user -M "$A@" stop 'hermes-worker-*.scope' \
           'hermes-fg-*.scope'
       check that
       `fuser state.db state.db-wal state.db-shm` (psmisc) names nobody,
       move state.db, state.db-wal and state.db-shm away together,
       repeat the last command.
    5. Remove restore-copy.db, start the sockets and both units again.
    Never `borgbackup-restore` / `clan backups restore` for this: they
    cd / and extract over the live tree. Remove $T afterwards.
  - Last test restore: 2026-12-06, som-nas-2026-12-06T04:31:47, ok
    (list + extract of egg's config.yaml and memories/ to /var/tmp,
    sha256 equal to live except config.yaml, changed live after the
    run; temp dir removed).
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  agentCfgs = config.services.hyperhermes.agents;
  agents = lib.attrNames agentCfgs;
  hermesHome =
    a: if agentCfgs.${a}.lockedConfig then "/var/lib/hermes/${a}/home" else "/var/lib/hermes/${a}/state/.hermes";
  dumpRoot = "/var/lib/hermes-backup";
  gamedata = "/home/dave-hermes/scratch/omd2/gamedata";
  homes = map (a: "/home/${a}") agents;
  states = map hermesHome agents;

  dump = pkgs.writers.writePython3 "hermes-state-dump" { flakeIgnore = [ "E501" ]; } (
    builtins.readFile ./state-dump.py
  );
  # A command per agent, run as that agent (%a: name, %h: HERMES_HOME).
  asEach =
    cmd:
    lib.concatMapStrings (a: ''
      setpriv --reuid=${a} --regid=users --init-groups --no-new-privs -- \
        ${lib.replaceStrings [ "%a" "%h" ] [ a (lib.escapeShellArg (hermesHome a)) ] cmd}
    '') agents;
in
{
  systemd.tmpfiles.rules = [
    "d ${dumpRoot} 0755 root root - -"
  ]
  ++ map (a: "d ${dumpRoot}/${a} 0700 ${a} users - -") agents;

  # One oneshot that dumps every agent in turn, each as its own uid, and
  # one that removes the copies again after the run (they are only for
  # borg; ~1.5G on the system disk otherwise).
  systemd.services = {
    hermes-state-dump = {
      description = "Consistent copies of the hermes agents' SQLite databases for borg";
      serviceConfig = {
        Type = "oneshot";
        Nice = 19;
        IOSchedulingClass = "idle";
      };
      path = [ pkgs.util-linux ];
      script = ''
        rc=0
        ${asEach "${dump} %h ${dumpRoot}/%a/dump || rc=1"}
        if [ "$rc" != 0 ]; then
          systemctl start --no-block hermes-state-dump-failed.service
        fi
      '';
    };
    # Only a marker: failed, so the failed-unit alert names the problem
    # (the dump's journal has which file), while the backup still runs.
    hermes-state-dump-failed = {
      description = "Some hermes agent databases could not be copied for the backup (see hermes-state-dump's journal)";
      serviceConfig.Type = "oneshot";
      script = "exit 1";
    };
    hermes-state-dump-clean = {
      description = "Remove the hermes agents' database copies after the backup";
      serviceConfig.Type = "oneshot";
      path = [ pkgs.util-linux pkgs.coreutils ];
      script = asEach "rm -rf ${dumpRoot}/%a/dump ${dumpRoot}/%a/dump.new";
    };
  };

  clan.core.state.hermes-agents = {
    folders = homes ++ [ gamedata ] ++ states ++ [ dumpRoot ];
    # The borg job's ExecStartPre / ExecStopPost run them (as
    # pre-backup-hermes-agents / post-backup-hermes-agents).
    preBackupScript = "${config.systemd.package}/bin/systemctl start hermes-state-dump.service";
    postBackupScript = "${config.systemd.package}/bin/systemctl start hermes-state-dump-clean.service";
  };
  # dave.nix backs up /home on Dave's desktops; on som /home holds only
  # the per-user datasets' mountpoints (and other people's homes): the
  # agents' homes above are the backup here.
  clan.core.state.HOME.folders = lib.mkForce [ ];

  # Patterns: the first match wins, so the gamedata include beats the
  # scratch exclude.
  services.borgbackup.jobs.nas = {
    patterns = [
      "+ sh:${gamedata}"
    ]
    ++ lib.concatMap (h: [
      "! sh:${h}/scratch"
      "! sh:${h}/.cache"
      "! sh:${h}/.local/share/containers"
      "! sh:${h}/.local/state/sbox"
    ]) homes
    ++ lib.concatMap (s: [
      # live databases; their copies are under ${dumpRoot}
      "- sh:${s}/**/*.db"
      "- sh:${s}/**/*.db-wal"
      "- sh:${s}/**/*.db-shm"
      "- sh:${s}/**/*.db-journal"
      "- sh:${s}/**/*.sqlite"
      "- sh:${s}/**/*.sqlite3"
      "- sh:${s}/**/*.sock"
      "! sh:${s}/cache"
      "! sh:${s}/image_cache"
      "! sh:${s}/audio_cache"
      "! sh:${s}/browser_screenshots"
      "! sh:${s}/browser-profile"
      "! sh:${s}/sandboxes"
      "! sh:${s}/logs"
      "! sh:${s}/lsp"
      "! sh:${s}/tools"
      "! sh:${s}/profiles/*/cache"
      "! sh:${s}/profiles/*/image_cache"
      "! sh:${s}/profiles/*/audio_cache"
      "! sh:${s}/profiles/*/browser_screenshots"
      "! sh:${s}/profiles/*/logs"
    ]) states;
    # Each given path stays on its own filesystem: datasets mounted
    # inside a home are skipped even without a pattern.
    extraCreateArgs = [ "--one-file-system" ];
    startAt = lib.mkForce "*-*-* 04:30:00 Asia/Bangkok"; # som runs on UTC
  };
}
