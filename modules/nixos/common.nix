# Fleet-wide defaults for every machine but the installer (imported by each
# machine's configuration.nix): immutable users, dave's default uid, the
# hardware/NTP/GC basics below. Settings here use lib.mkDefault so machines
# can override them; see CONVENTIONS.md.
{
  config,
  lib,
  ...
}: {
  imports = [
    ./all-hardware.nix
    ./timedated-ntp.nix
    ./fast-nix-gc
    # reaps daemon workers whose client is gone; worker/gc.lock metrics
    ./nix-daemon-reaper
    ./ghostty-terminfo.nix
    ./networkmanager-restart-late.nix
    ./no-ca-derivations.nix
    ./security-fixes.nix
    # hyper.backupDumps: database copies for the borg backup
    ./backup-dumps.nix
    # every PostgreSQL database dumped for it
    ./postgres-dumps
    # PostgreSQL's text indexes rebuilt after a glibc change
    ./postgres-collation
    # build fixes for what nixpkgs-unstable ships broken
    ./nixpkgs-fixes.nix
    # kernel fix for AMD chipsets: a restart could hang
    ./sp5100-tco-wake-waiters
    ./self-heal
    # no deploy rolls back a newer one, whoever deploys (docs/agave.md)
    ./fleet-deploy-guard
    ./zfs-mount-guard
    # the one "reboot needed" rule: badge, deploy tools, alert metric
    ./restart-needed
    # bounded stops of nspawn containers (reboots wait for none for long)
    ./container-stop.nix
    # borg backups resume after a restart; deploys never wait for them
    ./borgbackup-resume
  ];
  users.mutableUsers = false;

  # Live switches confirm or roll back (docs/self-heal.md).
  hyper.selfHeal.enable = lib.mkDefault true;

  # A live switch never restarts wpa_supplicant: on a Wi-Fi uplink (nas via
  # role-parasit, vit, amy, joy) a restart mid-switch dropped the link and
  # the switch never finished its restart step, leaving the machine without
  # sshd until a power-cycle (nixpkgs bump to 26.11.20261116, whose only
  # change to the unit was tzdata's path). The new unit takes over at the
  # next boot or a manual restart. Cause not yet proven: see
  # fleet-change-delegation's recurring-unit-failures.md.
  systemd.services.wpa_supplicant.restartIfChanged = lib.mkDefault false;

  # Only decides the id for a dave that doesn't exist yet: update-users-groups.pl
  # refuses to renumber a live account. amy pins 1001 (grmpf owns 1000 there).
  users.users.dave.uid = lib.mkDefault 1000;

  # spaces' base module imports nixpkgs' profiles/perlless.nix, which flips
  # services.userborn + system.etc.overlay to mkDefault true. That combo
  # rebuilds the user DB from scratch (the overlay masks the existing
  # /etc/passwd) and userborn's allocator lets a uid-less user (dave, clan
  # users role) steal a uid a later user declares statically (grmpf uid 1000)
  # -- the 2026-07-23 amy lockout. Pin both off until userborn's allocator
  # reserves static ids (https://github.com/nikstur/userborn) and the
  # etc-overlay migration is done deliberately (reboot cutover, uids pinned).
  # Plain definitions override perlless' mkDefault; no mkForce needed.
  services.userborn.enable = false;
  system.etc.overlay.enable = false;

  programs.fish.enable = true;

  services.openssh.enable = true;
  # Keys only, fleet-wide: keyboard-interactive is PAM's password path, and
  # on a machine that turns pam_unix on for sshd (nas, for one user's
  # PasswordAuthentication) it would admit a password for every user.
  services.openssh.settings.KbdInteractiveAuthentication = lib.mkDefault false;
  # Only keys this repo declares (/etc/ssh/authorized_keys.d): a key someone
  # or something put into a ~/.ssh/authorized_keys logs in nowhere (edi had
  # such a root key for months, security-audit 2026-12-20).
  services.openssh.authorizedKeysInHomedir = lib.mkDefault false;

  # No Multipath TCP: nothing here uses it, but Go services listen with it
  # by default, so remote peers reach that kernel code before any login
  # (CVE-2026-146285 and others, memory exhaustion). Only sockets opened
  # after the change follow it; Go falls back to plain TCP.
  # Per network namespace: containers with their own keep the default (on).
  boot.kernel.sysctl."net.mptcp.enabled" = lib.mkDefault 0;

  services.zerotierone.enable = lib.mkDefault true;
  services.zerotierone.joinNetworks = [
    "af415e486f4514ce" # home
  ];

  zramSwap.enable = true;
  zramSwap.memoryPercent = 100;

  # nix features
  # At most 10 builds at once on every machine: more (amy and som had 40,
  # each allowed every core) starves the machine's other work.
  nix.settings.max-jobs = lib.mkDefault 10;
  nix.settings.system-features = [
    "uid-range"
  ];
  nix.settings.auto-allocate-uids = true;
  # fsync every store path's files before Nix registers it as valid. Off
  # (Nix's default), a kernel panic or power cut shortly after a copy
  # leaves paths the DB calls valid with empty or truncated files
  # (vit 2026-12-16: 79 paths of a new generation, D-Bus config 0 bytes,
  # the machine booted unreachable). Costs ~10x on store writes (som, ZFS:
  # 200 MB of small files 1.6 s -> 17 s). docs/self-heal.md, part 7.
  nix.settings.fsync-store-paths = lib.mkDefault true;
  nix.settings.experimental-features = [
    "auto-allocate-uids"
    "cgroups"
    # No ca-derivations: ./no-ca-derivations.nix keeps it off (security).
  ];
}
