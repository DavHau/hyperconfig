# Self-heal

Machines that drop off the network get themselves back without a person
at the console. Trigger: on 2026-11-19 a live switch stopped sshd and every
mesh daemon on nas and vit and never started them again; only a
power-cycle brought them back. Code: `modules/nixos/self-heal/` (one
option namespace `hyper.selfHeal.*`, one state dir `/var/lib/selfheal`,
one CLI `selfheal`), enabled on every machine but the installer by
`modules/nixos/common.nix`.

## Parts

| # | Part | What it does | Status |
|---|---|---|---|
| 1 | Deploy guard | Every live switch must leave the machine reachable; otherwise restore stopped units, then roll back to the previous generation and reboot into it. | on main, not yet deployed |
| 2 | Hardware watchdog | Systemd pets `/dev/watchdog`; a hung kernel or PID 1 reboots. | on main, not yet deployed |
| 3 | Boot counting | systemd-boot machines (amy joy nas som vit) fall back to the last BLESSED entry when a new generation never boots reachable (core units, mesh, an anchor or an outside sighting). GRUB (bam edi sgp) and extlinux (cm-pi): not covered. | deployed (sshd-only gate); reachability gate on main, not yet deployed |
| 4 | Runtime watchdog | A local timer notices "I am cut off" (not an upstream outage) and escalates: restart units, restart the network, reboot. | on main, not yet deployed |
| 5 | External power-cycle | Out of scope for now. | not planned |
| 6 | Emergency mode | A machine stuck in emergency/rescue mode reboots after a 10 min console countdown, unless someone uses it on purpose; the initrd emergency shell takes root's password. | on main, not yet deployed |
| 7 | Store integrity | Store paths are fsynced before Nix registers them (`fsync-store-paths`); before any boot entry or live switch the new closure's paths are verified on disk, repaired from the caches, and the switch is refused (`REBOOT-REFUSED-CORRUPT`) when that fails. | on main, not yet deployed |
| 8 | Hangs and slow disks | A task blocked for 10 min or a locked-up CPU panics and reboots the machine (vit); unwritten data is bounded so that a slow disk stays below that; a boot after a panic pages. | on main, not yet deployed |
| 9 | Root disk errors | When ext4 or XFS has stopped the root file system after disk errors, the machine panics and reboots, once; again only after a clean end or 24 h of uptime (vit, sgp, cm-pi, bam). | on main, not yet deployed |

Part 10 reports after each boot how the last one ended: planned, panic,
stopped root or power cut, also without EFI variables (on main, not yet
deployed).

## Health

`selfheal health [--level deploy|local|boot] [--json]` (exit 0 = healthy):

- deploy (part 1): sshd active, listening on each configured port (one
  item per port, `ss -ltn`), every mesh daemon the machine runs active (derived from
  its config: zerotierone, yggdrasil; mycelium/tailscale where
  enabled), and at least one anchor answering ICMP or TCP 22 within 2 s.
  Anchors: edi, sgp and bam (minus the machine itself) at every overlay
  address the repo knows (`<m>.d` = yggdrasil, `<m>.wg-edi`, `<m>.wg-vault`
  from the clan services' /etc/hosts lines, zt-eu from
  `vars/shared/zerotier-ip-<m>-zt-eu`). Option `hyper.selfHeal.anchors`.
- local: sshd, a link up, and any default route's gateway answering
  (ICMP, or ARP for IPv4; v4 and v6, every uplink). Never looks past the
  gateway, so an upstream outage is not a local fault.
- boot (part 3): sshd; the core units (`bootHealth.coreUnits`: D-Bus,
  logind, NetworkManager / systemd-networkd where enabled); with
  `bootHealth.requireReach` (default on) every mesh daemon plus `reach`:
  an anchor answers over an overlay, or this boot was reached from outside
  (`selfheal confirm` over ssh, the Tang peer's `peer-info`; recorded in
  /run/selfheal/seen.json with the boot id). Roaming laptops pass `reach`
  while they have no default route or no internet. Plus link and gateway
  where `bootHealth.requireGateway` is on.

A ping alone is not enough: on nas the link and kernel WireGuard kept
running while sshd and the mesh daemons were gone.

## Part 1: deploy guard

1. clan runs `nix-env -p /nix/var/nix/profiles/system --set <new>`, then
   `switch-to-configuration boot`, then `switch`. The guard is a
   `system.preSwitchChecks` entry of the NEW system. For `switch` to a
   system other than the running one it records the running system
   (`/run/current-system`; the profile already points at the new one) and
   the deploy health as a baseline (a 2-3 s probe), and arms a transient
   timer, `selfheal-deploy-guard-<token>.timer`, 15 min out. Transient
   units live in /run/systemd/transient; switch-to-configuration only
   touches units in /etc/systemd/system, so the switch can't stop the
   timer (a `daemon-reexec` keeps it too). The check never fails the
   switch because of its own errors.
2. When the timer fires, only the items that were healthy at arming are
   judged (`selfheal status` lists them): a unit that was already dead, or
   anchors unreachable on an offline laptop, can't make the switch look
   bad.
   - healthy: confirmed. If a switch still runs (a clan-switch-*/clan-boot-*
     unit or a switch-to-configuration process), it re-checks every 5 min
     and confirms once the switch is done (at most 60 min after arming),
     since a long switch can still stop units in its later phases.
   - a hold re-arms for its expiry and does nothing else.
   - only the anchors fail (sshd and the mesh daemons fine): it is an
     upstream outage only by Dave's definition, "the gateway answers, the
     internet AND the mesh don't":
     - the own link and default gateway must answer, and
     - NOT (the internet answers, `hyper.selfHeal.internetProbes`:
       1.1.1.1, 9.9.9.9 and two IPv6 resolvers, ICMP or TCP 443, AND the
       anchors answer TCP 22 on their public addresses, `anchorsPublic`: sgp's
       38.89.142.76 and the first two (alphabetical) of edi's ACME names,
       derived from the repo; an empty list is an eval warning).
       Internet up and the anchors publicly reachable means this machine's
       overlays are broken (firewall, routes, mesh config): a local fault,
       restored and rolled back below. Internet up but the anchors silent
       on every address means the anchors are down: upstream.
     An upstream outage (casa uplink, edi+sgp+bam down) re-checks every
     5 min and is confirmed after 60 min (`how=upstream`); never a
     restore, rollback or reboot.
     Roaming machines (`hyper.selfHeal.roaming`: amy, joy) skip the
     link/gateway/internet tests: as long as sshd and the mesh daemons run,
     failing anchors are the laptop being offline (no Wi-Fi in range, a
     captive portal). A switch that stops sshd or a mesh daemon on a laptop
     is still rolled back; an overlay-only cut-off on a laptop (firewall or
     mesh config, daemons running) is never undone.
     Accepted gaps of this definition (no false reboot, but no rollback):
     - a switch that breaks the resolver: edi's public names don't
       resolve, so on sgp (whose only public anchors they are) an overlay
       cut-off plus a broken resolver counts as upstream. sgp stays
       reachable on its public IP, port 21, while sshd runs.
     - a switch that breaks this machine's own internet egress (default
       route, NAT, nft output) while the gateway still answers ICMP counts
       as upstream and is confirmed after 60 min.
   - otherwise restore at once, even while a switch still runs (it is
     cheap; if the switch later completes, the units started early may run
     their old definition until restarted, which a restart of them or the
     next deploy fixes): `systemctl start multi-user.target`, sshd and the mesh
     units (after `reset-failed`), then re-check for 2 min (at least 5
     checks, on the monotonic clock, so a suspend inside the window does
     not cut it short).
   - still unhealthy: if a switch still runs, wait for it in 5 min steps
     up to 60 min after arming. Then roll back: kill the hung switch,
     `nix-env -p /nix/var/nix/profiles/system --set <prev>`,
     `NIXOS_NO_CHECK=1 <prev>/bin/switch-to-configuration boot`, write
     the rollback flag, `systemctl reboot`. If prev is gone or its boot step
     fails it reboots anyway (into the new generation's entry): a fresh boot
     beats staying locked out. The flag says so. A reboot whose stop jobs
     hang is forced by reboot.target's own 30 min job timeout.
   - unattended reboots off (`hyper.selfHeal.unattendedReboot`, default
     `!roaming`: amy, joy; their disks ask for a passphrase at boot, so
     a reboot leaves them dead at the prompt): the rollback flag is
     written first, then `NIXOS_NO_CHECK=1 <prev>/bin/switch-to-configuration
     switch` (live, `how=switch`), never a reboot. If prev is gone or that
     switch fails, nothing more happens automatically (`how=none`, the
     system profile reset to the running generation; `how=switching` = it
     died mid-switch): the
     flag pages and blocks deploys, `wall` tells the console, Dave looks.
     The other reboot paths are off there too: emergency reboot, hardware
     watchdog, boot-counting reboots; the runtime watchdog is `report`.
3. A pending deploy survives a reboot: at boot it is re-armed if the new
   system booted, dropped if another one did.
4. After a rollback, `/var/lib/selfheal/deploy-guard/rolled-back` blocks
   every `switch` and `boot` to the machine (clan's deploy fails at its
   first step) with one line:
   `selfheal: <host> rolled back <from> -> <to> at <time> (<reason>); inspect, then run `selfheal clear` on <host> (if not on PATH: <python> <selfheal.py> --config <json> clear)`.
   Metric `selfheal_deploy_guard_rolled_back{reason}` = 1 pages Telegram
   ("Deploy rolled back", `modules/nixos/monitoring-alerts.nix`), repeated
   daily until `selfheal clear`.
   A refused deploy has already set the profile (clan's `nix-env --set`
   runs before the refused boot step): the boot entry stays on the rolled
   back system, but `nix-env -p /nix/var/nix/profiles/system --rollback`
   (or the next deploy) puts the profile back.

First rollout gap: until a machine has run one guarded generation, the
system a rollback returns to predates the guard. After such a rollback
there is no `selfheal` on PATH (use the full command from the block line),
no selfheal-boot.service and no selfheal.alloy, so the page most likely
never fires (the metric written before the reboot lands in /run and is
lost), and deploy-parallel.sh sees exit 127 and deploys; clan then fails
at its boot step with the block line. Watch the first guarded deploy of
each machine by hand.

`deploy-parallel.sh` (fleet-change-delegation skill) skips a blocked
machine (`<m> BLOCKED-ROLLED-BACK <reason>`) and runs `selfheal confirm`
after each deploy, so a healthy machine is confirmed at once instead of
after 15 min.

Also tested (same check): an overlay-only cut-off (gateway, internet and
the anchor's public address answer) is rolled back; a roaming machine
without any route is confirmed how=upstream; a healthy machine waits for
a still running switch before it confirms. On the laptops (amy, joy:
`hyper.selfHeal.roaming`) being offline never rolls back; only a stopped
sshd or mesh daemon does.

### Commands (root, on the machine)

| Command | What |
|---|---|
| `selfheal status [--json]` | pending deploy, hold, rollback flag, last actions |
| `selfheal status --blocked` | prints the block line and exits 3 if the flag is set |
| `selfheal confirm` | runs the deploy health check (items healthy at arming); disarms if healthy |
| `selfheal confirm --force` | disarms without checking |
| `selfheal hold <minutes>` | no restore, no rollback until then (max 24 h); for deliberate cut-off experiments |
| `selfheal hold 0` / `selfheal release` | end the hold; a pending deploy is assessed 5 min later |
| `selfheal clear` | remove the rollback flag: deploys allowed again |
| `selfheal health` | the health check above |
| `selfheal deploy-guard arm [toplevel]` | arm by hand (e.g. after a `NIXOS_NO_CHECK=1` switch) |

Logs: `journalctl -u 'selfheal-*'` (the arming: the clan-switch-* unit's journal), `/var/lib/selfheal/log.jsonl`.

### NIXOS_NO_CHECK

`NIXOS_NO_CHECK=1` (clan forwards it) skips every pre-switch check,
the guard's included: nothing is armed, and a rollback flag does not block.
Use it only when you mean "no guard"; `selfheal hold` is the normal way to
keep a deliberate cut-off.

## Part 2: hardware watchdog

`modules/nixos/self-heal/hardware-watchdog.nix` sets
`RuntimeWatchdogSec=30s` and `RebootWatchdogSec=10min` (systemd's
default, already in effect; pinned so it is explicit) (options
`hyper.selfHeal.hardwareWatchdog.{enable,runtime,reboot}`). systemd pings
the device every 7.5-15 s from its main loop; if the kernel or PID 1 hangs
for 30 s the board resets the machine. PID 1 doesn't ping while it
re-execs or reloads during a switch: <= 3.3 s on every machine but som,
where it took 25 s (2026-11-19), so som runs 2 min. It only catches full
hangs, never "sshd stopped".
Where no device exists systemd logs it and carries on.

`RebootWatchdogSec` guards the end of a restart, after the units have
stopped. A poweroff has no watchdog, and the drivers used here stop it when
the kernel begins its own restart, so a hang in there isn't covered without
`restartDriver` (below). In the
sync and the killing of leftover processes (up to 2 x 90 s) nobody pings, so
the value must be well above 3 min plus a slow sync. A device that refuses
the value is switched off by systemd. cm-pi did that until 2026-12-29 (10 min
asked, 357 s possible); it has 350 s now. `selfheal-hardware-watchdog` checks
both timeouts at boot and at every switch and fails when one isn't accepted
(alert "Systemd unit failed"). It knows iTCO's limit (613 s), which that
driver doesn't tell; with another such driver a refusal shows only after the
next restart. A machine without a device passes.

| Machine | Device | Setting |
|---|---|---|
| bam | SP5100 TCO (live, 2026-11-20) | on, also through a restart (`restartDriver`) |
| som | SP5100 TCO (live) | on, **2 min** (re-exec/reload took up to 25 s) |
| edi | iTCO_wdt (live) | on |
| cm-pi | StarFive (live, max 357 s) | on, **350 s** for a restart |
| vit | iTCO (already had 30 s; now from the module) | on |
| joy | Intel 13th gen (Framework 12): iTCO expected; offline, unchecked | on |
| nas | two devices (live, 2026-12-05): `intel_oc_wdt` (watchdog0, 60 s, max 1024 s) and `iTCO_wdt` (Lynx Point TCO, watchdog1, NO_REBOOT cleared at probe) | on, **iTCO_wdt**: `machines/nas/self-heal.nix` blacklists `intel_oc_wdt` (systemd only drives `/dev/watchdog0`; iTCO is the driver edi and vit run, the overclocking watchdog was never proven to reset this board), so iTCO becomes watchdog0. Live before this: RuntimeWatchdogUSec=0 (nas ran a system older than part 2) |
| sgp | none (Proxmox VM without i6300esb) | on, inert; would need the provider to add a virtual watchdog |
| amy | AMD FCH (`i2c_piix4` in facter.json): SP5100 TCO | **off**: sp5100_tco has no suspend hooks, so in s2idle nobody pings it and it could reset amy mid-sleep. Enable after a suspend test on amy. |

**`restartDriver`** (bam: `sp5100_tco`). On 2026-12-31 bam did not come back
from the nightly restart; someone had to switch it off and on 9 h later. Its
shutdown was orderly, root file system included, and the disks kept running,
so it stood still in the kernel's own restart, the firmware or the first
seconds of the next start. There the watchdog is off: `sp5100_tco`, like
the other drivers here, stops it as the kernel's restart begins. With the
option it keeps running (`watchdog.stop_on_reboot=0`), and the initrd loads
the driver, which stops a timer that outlived the reset.

**Not yet proven: that this watchdog can reset bam at all.** It counts and is
pinged, but no reset by it was ever seen on bam or som. If it can't, the hang
may also have been at the end of systemd-shutdown, and the table's "reset"
doesn't hold. Only a provoked hang shows it, with someone at the machine.

| Hang in | Without | With |
|---|---|---|
| the end of systemd-shutdown | reset after `RebootWatchdogSec` | same |
| the kernel's restart (devices, the reset itself) | stands still | reset after `RebootWatchdogSec` |
| firmware, boot loader, kernel until the initrd | stands still | reset only if the board's timer outlives the reset: **not known**, AMD's guide for an older chip suggests that it doesn't |
| initrd, until the real system's PID 1 opens the device | stands still | same |

It works from the second restart on: the one that brings the kernel
parameter still runs without it. What follows if the timer outlives the reset:

- **Before a firmware update, and before a longer stay in the firmware setup,
  the GRUB menu or another boot medium, power the machine off** (`systemctl
  poweroff`, which stops the timer) instead of restarting it: 10 min after the
  restart it could reset the machine.
- Force a restart with `systemctl reboot --force`, not with `reboot -f` or
  `systemctl reboot -ff`: these skip systemd-shutdown and leave at most 30 s,
  less than bam's firmware needs. `halt -f` ends in a reset in any case; what
  the timer does after `poweroff -f` is not known.

Set it on another machine only with the driver that machine really uses (a
timer that outlives the reset must be stopped in the initrd, which may wait for
an unlock), and only where PID 1 loads its units well within
`RuntimeWatchdogSec`: it is watched from its first moment then. som needed 25 s
for that once.

After a reset by the watchdog `selfheal boot` says so where the hardware does
(`selfheal_boot_after_watchdog_timestamp_seconds{source}`, alert "Hardware
watchdog ended a hang", digest): from the kernel's line "Previous system reset
reason [0x...]" on AMD, or the driver's `bootstatus` (`sp5100_tco`). iTCO_wdt
and cm-pi's driver don't tell, so edi, vit, joy, nas and cm-pi report a power
cut or an unknown end (part 10), or nothing after an orderly shutdown. Bit 25 of the AMD register is the
watchdog. Bit 19 beside it, a reset through port 0xCF9 such as the kernel's
own, suggests that the hang came after that reset: in the firmware, the boot
loader or the kernel before it clears the register.

On first deploy check: `systemctl show -P RuntimeWatchdogUSec` = 30s and
`cat /sys/class/watchdog/watchdog0/state` = active (nas: and
`/sys/class/watchdog/watchdog0/identity` = iTCO_wdt, after a reboot: the
blacklist doesn't unload a loaded module).

**It does NOT catch emergency or rescue mode.** There PID 1 runs fine and
keeps petting the device, so the machine sits in emergency mode forever
(nas, 2026-11-19, 15 days). It only covers a frozen kernel or PID 1.
Emergency mode is part 6.

## Part 3: boot counting

`modules/nixos/self-heal/boot-counting.nix`, on every machine with
systemd-boot (amy joy nas som vit; GRUB on bam edi sgp and extlinux on
cm-pi have no boot counting in NixOS: there parts 1, 2 and 4 must do).
Options: `hyper.selfHeal.bootCounting.{enable,tries}` (default: on where
systemd-boot is, 2 tries), `hyper.selfHeal.bootHealth.{requireGateway,
timeout,interval,tangPeers}` (default: gateway required unless
`hyper.selfHeal.roaming`, 10 min, every 10 s, no Tang peers).

How systemd-boot counts (nixpkgs `bootCounting`, systemd 262):

1. The boot loader installer writes every NEW entry file as
   `nixos-<hash of its contents>+2.conf`. An entry whose contents already
   exist on the ESP keeps its file name, counter or not: a blessed entry
   stays blessed, a counting one keeps counting. "Contents" leaves out the
   `built on <date>` in the title (`boot-entries.patch`, below).
2. systemd-boot renames the entry it picks BEFORE it loads the kernel
   (`+2` -> `+1-1` -> `+0-2`) and sets `LoaderBootCountPath`. `loader.conf`
   says `preferred <the profile's entry>` and `default nixos-*`: an entry
   at `+0` is bad, so `preferred` skips it and `default` picks the newest
   entry that is not bad.
3. In stage 2, only on a counted boot, systemd-bless-boot-generator pulls
   in `systemd-bless-boot.service`, which waits for boot-complete.target
   and then drops the counter (`nixos-<hash>.conf`: blessed, never counted
   again). A blessed or uncounted boot runs neither.
4. `selfheal-boot-healthy.service` is `RequiredBy` + `Before`
   boot-complete.target (after network-online, sshd, selfheal-boot): it
   runs `selfheal boot-health`, which retries `selfheal health --level
   boot` (healthy twice, 1 s apart) for up to 10 min, counted on the
   monotonic clock from the gate's own start (after network-online and
   sshd; slow units elsewhere in the boot don't eat it, and a clock step
   by timesyncd can't cut it short). Healthy: the boot is blessed. Still unhealthy: the unit fails, the boot is not blessed, and
   it restarts the machine so systemd-boot spends the next try, but only
   when all of these hold:
   - the boot is try-counted: `LoaderBootCountPath` set and
     `systemd-bless-boot status` = indeterminate or dirty;
   - this boot spent one of the `tries` (done <= tries). An entry at `+0`
     is only booted again when every entry is bad; restarting would pick
     it again, so it stays up;
   - no `selfheal hold` (logged as `boot-unhealthy ... reboot=no why=held
     until ...`) and no switch running (`why=a switch is running`; the
     restart itself runs under the CLI's lock, right after this check);
   - on vit and som, a Tang peer answers (`bootHealth.tangPeers`, below).

   When one of these blocks, the gate fails once and is not retried: the
   boot stays up, unblessed, with one try spent, and nothing restarts it
   (the deploy guard, part 4 or a person still can). A blessed or uncounted
   entry never restarts from here, so there is no loop: at most 2
   self-restarts per boot entry (a rollback writes a fresh entry for the
   same system), then the previous entry, which is blessed.
5. `selfheal_boot_fallback` = 1 (selfheal-boot.service writes it at boot,
   the deploy guard's pre-switch check rewrites it) while the system
   profile's boot entry is bad (`+0-N`: the next boot would take an older
   entry) or, at boot, while the booted system is not the profile (fell
   back, or someone picked an older entry). Warning "Booted an older
   generation" in the digest after 30 min. `selfheal_boot_health_ok` holds
   the last gate result.
6. A `switch` or `boot` of the system profile whose entry is bad gives
   that entry fresh tries: the pre-switch check renames
   `nixos-<h>+0-N.conf` to `nixos-<h>+2.conf` (event `boot-entry-retry`).
   Someone just chose that system again; without the rename the builder
   keeps the bad name (same contents), and the next boot would silently
   take the older entry. The new name comes only from the entry's own file
   name. An entry that keeps failing never gets there by itself: nothing
   that runs at boot does, and the deploy guard's rollback skips the
   pre-switch checks. A deploy job is nobody's choice either: `auto-deploy`
   (the nightly run, Agave's deploys, the reboots of `deploy-parallel.sh`)
   runs `boot` with `SELFHEAL_NO_FRESH_TRIES=1`, which leaves a bad entry
   bad. It also stops before any write when all entries of that system are
   bad: a server is not rebooted into its fallback (exit 7,
   `REBOOT-NEEDED-MANUAL`), a laptop's next boot is not called main (exit
   5). A person who wants the 2 tries: `AUTO_DEPLOY_FORCE=1 auto-deploy
   apply <m> reboot` (a laptop: `boot`), or `switch-to-configuration boot`
   on the machine. A live switch gives fresh tries whoever runs it, also
   through clan (`deploy-parallel.sh`), which runs `boot` before `switch`.
   No fresh tries while the running boot is that entry's last try and may
   still be blessed.

7. Reachability, not just "it booted" (since 2026-12-16). On that day vit
   booted a generation whose D-Bus config was empty (part 7): no D-Bus, so
   no NetworkManager, no network, unreachable for 6 h, yet the old gate
   (sshd listening, vit had `requireGateway = false`) blessed it in 1 s.
   The gate now needs the core units, the mesh daemons and `reach` (Health
   above), and waits up to 15 min (`bootHealth.timeout`, default 900 s).
   - Upstream outage at boot (only `reach` fails, the gateway answers, the
     internet and the anchors' public addresses are silent): the gate waits
     another `bootHealth.upstreamWait` (1 h, `boot-upstream-waiting`), then
     stays up unblessed; it never restarts for it (a restart can't fix
     upstream, and an older generation would not reach the anchors
     either).
   - Laptops (`roaming`): `reach` passes offline (no default route, or no
     internet); internet up while no anchor answers fails (the new system
     broke the overlays; caveat: a network that blocks the overlays'
     UDP does the same, and two such boots of a new generation mark it
     bad, so the laptop boots the older one until the next deploy). They
     never restart on their own anyway
     (`unattendedReboot` off): a failed gate leaves the entry counting,
     and Dave's next reboot spends a try.
8. The loader default follows the last blessed boot. After
   systemd-bless-boot has renamed the entry (blessed, no counter left),
   `selfheal-boot-default.service` runs `bootctl set-default <entry>`
   (`LoaderEntryDefault`, event `boot-default`). Never before the rename:
   systemd-boot's default lookup ignores counters, so a default naming a
   still-counted entry (crash between gate and rename) would boot it
   again and again. systemd-boot picks (src/boot/boot.c): one-shot, then
   loader.conf's `preferred` (the newest generation, skipped once bad),
   then `LoaderEntryDefault`, then `default nixos-*`. Without the EFI
   variable a failed generation fell to the newest entry that is not bad,
   which can be another never-booted `+2` leftover (e.g. a generation that
   was only ever written as a boot entry). With it, the fallback is the
   last entry that booted reachable. The deploy guard's pre-switch check
   (every `boot` and `switch`) pins the running entry when the variable is
   unset or names a removed entry and the running boot is blessed or
   uncounted: that covers the first deploy of this change onto machines
   whose running entry was blessed by the old gate.
   Caveat: a hand-run `bootctl set-default` still loses to `preferred`
   while the preferred entry has tries left (vit 2026-12-16: the fallback
   to generation 234 needed the 235 entry renamed to `+0-2`).
9. Tang pair override. If the only blocker is "no Tang peer answers" and a
   core unit of this boot has failed (the generation broke itself, like vit's
   D-Bus), the gate restarts anyway when the runtime watchdog's record
   (the unit is `failed`, not merely starting)
   says the peer answered `peer-info` at most `peerSeenWindowMinutes`
   (60 min) before this boot began (D19's rule, `boot_peer_override`):
   the peer was up when we went down, so it can unlock us. A peer not seen
   then (a shared power cut, both booting) is never overridden; neither
   are the tries cap, a hold, a running switch or `unattendedReboot`.

What it does not cover: a generation that never reaches the gate, e.g.
one that ends in emergency.target (a failed mount without `nofail`, like
nas's pool11) or hangs before multi-user. PID 1 is alive there, so the
hardware watchdog does not fire either; only a power-cycle spends the next
try. The `link` item counts any interface that is up (on som the
container veths always are); the real signal is the gateway check.

### Entries keep their name (amy, 2026-12-31)

nixpkgs' installer puts `built on <date>` in each title: the ctime of the
system's store path. The daily `nix-optimise` moves that ctime, so the
first install on a later day gave the generation another hash, wrote it as
a new `+2` entry and removed the old file, blessing, spent tries and all.
`LoaderEntryDefault` then named a file that was gone. amy, vit and som run
`nix-optimise` and lost entries this way; nas does not run it.

`modules/nixos/self-heal/boot-entries.patch` (applied to the built
installer in `boot-counting.nix`; `boot_entries_test.py` runs in that build):

- An entry on the ESP that differs from the generation's only in that date
  IS the generation's entry: it keeps name, old date and counter. All else
  counts (generation number, specialisation, kernel, initrd, options), so
  two entries never share a file. Of several, a blessed one wins, else the
  one with the fewest tries left.
- The entry this boot came from and the one `LoaderEntryDefault` names stay,
  with their kernel and initrd, also when their generation is no longer
  listed, as long as their system is still in the store. One that can't be
  read (a disk error) stays too, with every kernel and initrd. Any other
  unreadable entry is no match and no reason to stop the install.
- `/nix/var/nix/gcroots/selfheal-boot-default` keeps the system of
  `LoaderEntryDefault`'s entry in the store: that entry has no counter, so
  without its system it would fail at every boot. The pre-switch check
  and `selfheal-boot-default.service` make it and move it with the default;
  meanwhile `selfheal-boot-default.new` holds the next one. The GC root
  sweep (`hyper.guestGcroots.hostRoots`) counts it as in use while the EFI
  variable exists. A default whose system is gone all the same, or whose
  entry can't be read, is replaced by the running blessed entry.
- An entry whose contents no longer match its name is written again.

Entries renamed before that: the pre-switch check (`boot` and `switch`)
looks for the running boot's entry under its new name, which it proves by
putting earlier dates into the title until the hash is the booted entry's
name. If this boot was blessed, it drops the counter (event
`boot-entry-reblessed`) and makes it the default. Only the entry that
booted: a system that was only switched to live has not shown that it
boots, and keeps its tries until the next boot. Other generations that were
blessed in earlier boots stay `+2`.

Activating a generation from before this fix (a rollback, by hand or by the
deploy guard) runs that generation's own installer, which can rename entries
again and drops the fallback's once its generation is gone. The next deploy
of a newer system blesses the running entry again, and only that one.

### With clan and the deploy guard

- clan runs `nix-env --set <new>` (a new generation number, so new entry
  contents), then `switch-to-configuration boot`: the new entry is `+2`
  and `preferred`. The live `switch` that follows touches neither entry:
  systemd-bless-boot has `restartIfChanged = false`, and the running boot
  was decided (blessed, or uncounted) at its own boot. The new
  generation's entry keeps `+2` as long as the machine does not restart;
  that is right, it never booted. The next boot spends its first try.
- If the live switch hangs and someone (or part 4) power-cycles, the new
  generation gets 2 boots to come up healthy before the previous entry
  boots. The 2026-11-19 failure boots fine from cold, so it is blessed.
- The deploy guard's rollback runs `nix-env --set <prev>` and
  `<prev>/bin/switch-to-configuration boot`. That is a new generation
  number with prev's system, so new entry contents (the entry carries the
  generation number): prev comes back as a
  fresh `+2` entry and is blessed on its first boot (prev booted healthy
  before). The older entry of the same system stays blessed. That is
  right: a prev that suddenly can't boot healthy (hardware) falls back
  further, to that older blessed entry.
- A deploy refused by the rollback flag has set the profile but not the
  boot entry: nothing changes for boot counting.

### Encrypted roots (vit, som) and roaming laptops

- vit (LUKS root, tang on som, initrd Wi-Fi + ssh) and som (ZFS root,
  tang on vit, clan-unlock): systemd-boot spends the try when it picks the
  entry, before the kernel. Waiting at the unlock, however long, costs
  nothing more. The gate is a stage-2 unit (the generator skips the
  initrd), so it only starts once the root is unlocked; its 10 min start
  only then.
- Each power-cycle while stuck at the unlock costs one try. A new
  generation power-cycled twice at the unlock is bad (`+0-2`) and the next
  boot takes the previous entry. That does not matter: the older
  generation needs the same key, so it waits at the same prompt, and once
  unlocked it is blessed. The bad entry stays bad: a deploy of a new
  generation writes a fresh `+2` entry; the same system gets fresh tries
  only when a person chooses it again (6). A blessed entry is never
  affected. The test covers exactly this.
- vit and som hold each other's Tang key (Dave's rule: never both down in
  the same window). If both restarted together (same bad generation
  deployed to both, or a casa power cut followed by a gateway that comes
  up late), each initrd would wait for the other's Tang, and
  `clan-unlock` goes through the other machine too: a person at a console
  would be needed. So on these two the gate restarts only while at least
  one Tang peer answers TCP 7654 at its link-local address
  (`hyper.selfHeal.bootHealth.tangPeers`: vit -> som `fe80::7a6e:1` on
  wlo1, som -> vit `fe80::7a6e:2` on br0, the stage-2 LAN interfaces; set
  in their configuration.nix). A peer that answers is up and unlocked, so
  it can unlock us after the restart. A peer that answers may itself be
  about to restart; so the gate first stops its own Tang
  (`tangd.socket`), looks again 15 s later and only then restarts: of two
  gates expiring together, neither restarts (both stay up). If the peer
  rule is the only blocker, the gate polls the peer every 30 s for up to
  1 h (a peer whose Wi-Fi or unlock comes late after a power cut), logged
  once as `boot-unhealthy-waiting`, and re-checks health each time: a
  boot that recovers meanwhile (the gateway back after the power cut) is
  blessed (`boot-healthy after=tang wait`), never restarted. A hold set
  before the gate decides, a running switch and the tries cap still win
  (a hold set during the 15 s withdraw takes effect only after it). The
  withdraw is skipped where no tangd.socket exists (not-found or masked; any other load state blocks); if our Tang can't
  be stopped, or comes back during the withdraw, the gate does not
  restart and keeps polling. Health is checked once more at the end of
  the withdraw: a boot that recovered meanwhile is blessed
  (`after=tang withdraw`). Our Tang is started again whenever the machine
  stays up (also on an error, on a SIGTERM of the gate during the
  withdraw, or when `systemctl reboot` fails: event
  `boot-reboot-failed`); deliberately not via ExecStopPost, which would
  bring it back during our own shutdown. While the gate waits (up to
  ~75 min), `systemctl is-system-running` reports `starting`.
  No peer by then: the boot stays up, unblessed
  (`why=no tang peer answers ...`). Options
  `bootHealth.{tangPollInterval,tangPollTimeout,tangWithdraw}`. An
  assertion requires tangPeers wherever `hyper.tangClient.servers` is
  set.
  The flip side: a generation that breaks the LAN on vit or som can't
  reach the peer either, so the gate never restarts it (a power-cycle,
  part 4 or a person must); on vit (sshd-only gate) such a generation is
  even blessed.
- Policy by class (`bootHealth.requireGateway`):

  | Machines | Gate | Why |
  |---|---|---|
  | nas, som | sshd + link + gateway | always on, wired or Wi-Fi; no gateway at boot = the new generation broke the network |
  | vit | sshd only, for now (`requireGateway = false` in its configuration.nix) | its Wi-Fi is a NetworkManager profile outside the repo; if it is user-owned (`permissions=user:...` or an agent-owned PSK) there is no gateway until Dave logs in, and every boot would spend a try. Turn it on once `nmcli -f NAME,TYPE,AUTOCONNECT c` and the profile's `permissions=`/`psk-flags=` show it comes up without a login. |
  | amy, joy (`hyper.selfHeal.roaming = true` in their configuration.nix) | sshd only | laptops boot offline on purpose (train, no Wi-Fi yet); sshd up proves the system came up |

  The repo has no laptop tag (amy and vit import `laptop.nix` for battery
  behaviour, but vit is always on), hence the explicit `roaming` option,
  which part 4 can reuse for its report-only mode. Under requireGateway a
  machine without any default route fails the gate ("no default route");
  with several uplinks any one gateway answering is enough.

### Operating it

- `bootctl list` shows the counters (`tries: 1 left, 1 done`);
  `$(dirname $(readlink -f $(command -v systemctl)))/../lib/systemd/systemd-bless-boot status`
  prints good/bad/indeterminate/clean for the running boot.
- Keep a broken boot up to debug it: `selfheal hold <minutes>` (it is
  persistent; set it before restarting into the new generation), or pick
  another entry in the boot menu.
- `bootctl set-default` does not beat `preferred`; the next deploy (any
  `switch-to-configuration boot`) writes `preferred` anew.
- Logs: `journalctl -u selfheal-boot-healthy`; events `boot-healthy`,
  `boot-unhealthy`, `boot-fallback` in `/var/lib/selfheal/log.jsonl`.

### Test

`checks.x86_64-linux.self-heal-boot-counting`
(`modules/nixos/self-heal/boot-counting-test.nix`, one systemd-boot VM
with generations A healthy, B without sshd, C with an initrd unit that
stands in for an unlock wait): (a) A is blessed on its counted first
boot; (b) B restarts itself twice (`+1-1`, `+0-2`), then A boots, stays
blessed and never restarts, even with sshd stopped; the deploy guard's
rollback path (`nix-env --set A` + `boot`) gives A a fresh `+2` that is
blessed; a hold keeps an unhealthy B up and unblessed; (c) two
power-cycles at the unlock stand-in mark C bad and the older A boots; a
single slow unlock costs one try and C is blessed; roaming: `--level
boot` passes on sshd alone without a default route, `--level local` and
the fleet default do not; a generation with a Tang peer (node `peer`,
TCP 7654): the peer answers when the gate expires but goes away while
the gate has withdrawn its own Tang (two simultaneous gates), so it stays
up unblessed and its Tang comes back; on the next try the peer comes back
during the polling and it restarts; a boot whose sshd comes up during the
Tang wait is blessed on the same boot, before the returning peer could
trigger a restart; a generation
with the uplink down fails on "no default route" and restarts; a running
`clan-switch-*` unit blocks the restart (`why=a switch is running`); a
`switch` to the profile renames its bad entry back to `+2`, and so does a
`boot`, but not a deploy job's; a store path
with a later ctime keeps its entry through a reinstall, blessed or with
its tries spent; an entry renamed by the old installer is good again; the
running entry outlives its deleted generation; with the fallback's
generation deleted, its system survives a restart into another one, a GC
and 400 days of GC root sweeps, and boots when the new one has failed.

## Part 7: store integrity

Why (vit 2026-12-16): Nix copies a path into the store and then records
it as valid in its SQLite database. `fsync-metadata` (on) makes the
database write durable; `fsync-store-paths` (off by default) would make
the file CONTENTS durable first. With it off, the database can say
"valid" while the file data still sits in the page cache. ext4 with
delayed allocation writes the directory entries and inodes in its journal
before the data blocks exist; a crash then leaves the files present but
empty or truncated after journal recovery. Nix never re-checks a valid
path, so nothing notices until the next boot runs it.
What happened: 08:03-08:14 a deploy copied generation 235's closure to
vit (dbus-1 created 08:14:53). The deploy's `switch-to-configuration`
called `syncfs()`, which waited more than 120 s for the writeback of
those gigabytes; vit runs `kernel.hung_task_panic = 1`, so at 08:17:52
the kernel panicked ("task .switch-to-conf blocked for more than 122
seconds", pstore) and rebooted. The next boot's fsck "recovering
journal": 79 new paths of 235 were registered but damaged (D-Bus config
0 bytes, CUDA/torch libraries truncated). At 09:24 the next deploy found
them valid, wrote 235's boot entry and rebooted cleanly into it.
Nix's "atomicity" is a rename of a finished temporary directory plus a
database transaction: atomic against a crashing process, not against
the kernel or the power going away, unless `fsync-store-paths` is on.

The fix, three layers:

- `nix.settings.fsync-store-paths = true` fleet-wide (common.nix).
  Measured on som (ZFS): copying a 200 MB closure of small files took
  1.6 s without, 17-19 s with it (~10x on store writes; builds and
  deploys of big closures get slower, everything else is untouched).
- `system.preSwitchChecks.self-heal-verify-closure`
  (`modules/nixos/self-heal/verify-closure.{nix,sh}`): every
  `switch-to-configuration boot|switch|test` lists the new system's
  closure minus the running and booted systems' closures, runs `nix store
  verify --no-trust` on those (hashes every file against the database),
  re-fetches damaged ones with `nix-store --repair-path` (substituters:
  `hyper.selfHeal.verifyClosure.substituters`, default the machine's own:
  ncro racing the fleet's harmonia caches, signatures required), and
  exits 1 with `REBOOT-REFUSED-CORRUPT` when a path stays damaged: no boot
  entry, no switch. Metric `selfheal_store_corrupt`. A check that cannot
  finish (timeout 30 min, crash) lets the switch go on. Verified once per
  boot per system (`/run/selfheal/verified/`).
- The deploy tools run the same script from the main being deployed,
  with the target's RUNNING nix, right after the copy and before anything
  else (the new system's own switch-to-configuration could be the damaged
  part): `auto-deploy apply` exits 9 (`REBOOT-REFUSED-CORRUPT`, nothing
  changed); `deploy-parallel.sh` writes `<m> REBOOT-REFUSED-CORRUPT` into
  `status`, notifies the orchestrator (`promise.py notify`) and exits 1.

Repairing a machine by hand: `nix copy --repair --to ssh-ng://<m>.d
<path>` does NOT repair a path that is valid on the target (Nix skips
valid paths before it looks at `--repair`; tested). On the target:
`nix store verify --no-trust -r <toplevel>` lists them, then
`nix-store --repair-path <paths>` (from its substituters; som's harmonia
at `http://som.d:5000` serves our own paths, signed `som.d-1`). Or run
`bash verify-closure.sh <toplevel>` there. A damaged path built on the
machine itself (in no cache) can't be re-fetched: delete it
(`nix-store --delete --ignore-liveness` is NOT safe on a live system;
rebuild the generation elsewhere, or `nix-build --check` it) before the
deploy.

## Part 4: runtime watchdog

`modules/nixos/self-heal/watchdog.nix` (options `hyper.selfHeal.watchdog.*`),
code in `selfheal.py` (section "runtime watchdog"). The timer
`selfheal-net-watchdog.timer` runs `selfheal watchdog tick` every minute
(first 2 min after boot). One tick probes in parallel, with the health
checks above (no second implementation):

- sshd: active and listening on its ports (`check_sshd`)
- S: sshd plus every mesh daemon active (`check_mesh`)
- G: a default route's gateway answers (`check_gateway`); if one exists
  but is silent, a LAN neighbour: an all-nodes ping (`ff02::1`) on the
  default route's interface answered by an address that isn't ours, or the
  tang peer's link-local address (`watchdog.lanPeers`). A neighbour counts
  only if it came in through a physical port with carrier: on a bridge,
  its MAC must sit on a real NIC member in `bridge fdb` (som's br0 also
  carries its nspawn containers' veths, which answer even when enp6s0 is
  dead). No default route at all (lease/RA lost, a config error) is our
  own fault: link, whatever the LAN says.
- I: one of `hyper.selfHeal.internetProbes` answers ICMP or TCP 443
- M: one overlay anchor answers (`check_anchors`, the deploy guard's anchors)

### Reachable

"Reachable by us" = sshd runs and listens AND M ok (some overlay,
yggdrasil, zerotier or wireguard, reaches an anchor: edi, sgp, bam). That
is how we get in; every path in we use is an overlay, so the brief's "I ok
and some path in" comes to the same. Each tick sorts the result into one
state (first match wins):

| State | Condition | Meaning | Action (modes repair and full) | Counts towards the reboot |
|---|---|---|---|---|
| ok | sshd, S, M ok | reachable | end the incident | - |
| services | sshd down or not listening | we can't get in | `reset-failed`, then start sshd, the mesh units and multi-user.target (the deploy guard's restore) | yes |
| degraded | sshd and M ok, a mesh daemon down | reachable, one overlay fewer | the same restore | never (warning alert after 1 h) |
| link | M down, gateway silent (or no default route), no LAN neighbour answers | our own link (vit's wedged Wi-Fi) | after 5 min: restart the uplink (NetworkManager, else wpa_supplicant; systemd-networkd); on vit first reload the Wi-Fi driver (`hyper.initrdWifi.reloadDriver`, shared with initrd-wifi-watchdog) | yes |
| noroute | M down, no default route, but a LAN neighbour answers on the uplink remembered from the last route | our DHCP/RA, or a router dead longer than its DHCP lease (~48 h; the RA route expires after 30 min) | the same uplink restart as link | never: a reboot can't bring back a lease from a dead router, and every healthy LAN machine would reboot daily |
| upstream | M down, and gateway silent but a LAN neighbour answers (the router is dead), or gateway ok and internet down | casa's router or ISP | nothing, ever: log + metric | never |
| anchors_down | M down, G and I ok, anchors silent on their public addresses (TCP 22) too | the anchors are down, not us | nothing | never |
| mesh | M down, G and I ok, the anchors answer on their public addresses (or none are known) | our overlays are wedged | restart the mesh daemons | only after `meshRebootAfter` (2 h) + up to `meshRebootJitter` (30 min, fixed per host) AND two mesh restarts: an anchor-side overlay outage (a bad zerotier/yggdrasil deploy on edi/sgp/bam) would otherwise reboot the whole fleet |

Repairs run only after a fault was seen on 2 ticks in a row
(`repairAfterTicks`: a deploy's stop window is shorter), each step at most
every 10 min, and never while a switch runs or `selfheal hold` is on (one
`watchdog-repairs-held` log line). The incident starts at the first
counted tick and ends at the first tick that isn't (ok, degraded,
noroute, upstream, anchors_down), so an upstream outage never adds to it.
Known residual of noroute: a route lost through our own fault while the
router lives and the LAN answers is restarted every 10 min but never
rebooted (planned: ask the remembered gateway directly, ARP/ND, and call
it link if it answers). A machine with no remembered uplink (fresh
state) only checks the tang peer, else link. A link
that flaps back for one tick every < 30 min therefore never reaches the
reboot: "reachable sometimes" is reachable. Unreachable (counted) for
30 min (`rebootAfter`) in mode full: reboot if every gate passes; a tick
that just ran a repair waits one more tick. If the running system came
from a live switch less than 24 h ago that the deploy guard never
confirmed (a pending deploy, or `/run/current-system` !=
`/run/booted-system` without a confirm), the deploy guard's rollback runs
instead, back to the last confirmed system (else the booted one). If
`systemctl reboot` can't be queued, the watchdog logs `reboot-failed` and
forces it (the same tail as the deploy guard's rollback).

### Gates

All must pass; the first that blocks is logged (`watchdog-reboot-blocked
gate=...`, `selfheal watchdog status`, metric
`selfheal_watchdog_reboot_blocked{gate}`):

1. boot-grace: up for at least 30 min.
2. daily-cap: no watchdog reboot or rollback in the last 24 h
   (`/var/lib/selfheal/watchdog/last-reboot.json`; a stamp from the future,
   a bad RTC, is ignored and logged).
3. switch: no clan-switch-*/clan-boot-* unit, no switch-to-configuration
   process, younger than `switchHungAfter` (the deploy guard's maxExtend,
   1 h). An older one is hung (a switch with the guard disarmed:
   NIXOS_NO_CHECK, by hand, arm-failed): it no longer holds repairs or the
   reboot, logged once as `switch-hung`.
4. hold: no `selfheal hold` (the same hold as the deploy guard's).
5. tang peer (vit <-> som, below).
6. seat (below).

### vit and som: never both in the same window

vit and som hold each other's tang key (`watchdog.tangPeer`, derived: we
run a tang server and our first tang server is the peer). Rule: they never
reboot in the same window.

1. A tick that wants to reboot first PUBLISHES its intent
   (`/run/selfheal/watchdog-peer.json`: rebootPending, intentAt, rebooting),
   then asks the peer, and waits at least one tick after publishing
   (gate `peer-handshake`), so a peer that starts wanting at the same time
   sees our intent before either acts.
2. Peer booted < 30 min ago (`peer-recent`), or committed to its reboot
   (`peer-rebooting`): refuse. Never overridden; both are bounded.
3. Both want to: the earlier intent goes first, a tie the lower name
   (som before vit). Both compare the same two published numbers, so they
   agree; the winner re-queries once before committing. The other then
   sees "rebooting", then the peer down or freshly booted.
4. Peer unreachable (`peer-down`, also no key yet): refuse until our own
   outage passes `peerOverrideHours` (6 h); vit (later in name order)
   waits `peerStaggerMinutes` (60 min, must exceed peerRecent + a boot)
   longer, so after a shared outage som goes at 6 h, vit sees som down or
   just booted and can only go at 7 h, after som is back.
5. The override needs a recent sighting (decision D19, gate
   `peer-unseen`): it applies only if the peer answered peer-info at most
   `peerSeenWindowMinutes` (60 min) before our outage began, or during
   it. "Our outage began" = our last tick classed ok or degraded
   (`lastReachable` in `/var/lib/selfheal/watchdog/state.json`, kept
   across reboots), so neither a reboot mid-outage (the override's own,
   a hardware watchdog reset, a power cut) nor a one-tick flap to
   noroute/upstream moves it later and locks a wedged machine out. A
   tick back in ok/degraded after a bad state asks the peer at once. A peer already gone before that, or never seen (first boot, no
   key yet), is never overridden: reboots cannot help when the peer was
   already unreachable before we were cut off, while a single wedged
   machine still self-heals because its peer was up. Every peer-info answer is
   written to `/var/lib/selfheal/watchdog/peer-seen.json` (wall clock,
   our boot id and uptime; survives our reboot); a tick without a reboot
   intent asks the peer every `peerSeenRefreshMinutes` (5 min, at most
   half the window: an assertion) to keep it fresh. Two stamps from one
   boot are compared on that boot's uptime clock (immune to NTP steps);
   otherwise each one's age (uptime clock for this boot, wall clock for
   an earlier one); a sighting > 5 min in the future (bad RTC) counts as
   never. `selfheal watchdog status` shows the last answer; metric
   `selfheal_watchdog_peer_last_seen_timestamp_seconds` (0 = never) and
   alert `selfheal-watchdog-peer-unseen` (no sighting for 2 h while the
   machine is ok: a missing peer key, a rotated host key, the peer down)
   surface a silently disabled override before an outage needs it.
   Residual: a wedged machine that recovers briefly (one ok tick) while
   its peer probe fails, then is cut off again for good, moves its outage
   start past the last sighting and is never overridden (a person must
   look; the blocked-reboot alert fires).
   Limit: the rule tells a shared outage apart only when the peer was
   gone more than the window before ours began (a LAN that fails in
   steps, a peer down for maintenance, no record at all). A LAN outage
   that cuts both at the same moment looks to each like a single wedged
   machine (the peer answered minutes before), so the trade-off below
   still holds for that case.

How we learn the peer's state: ssh to the peer as root with a dedicated
key (clan var `selfheal-peer-ssh`, shared by vit and som) whose
authorized_keys line is
`command="selfheal watchdog peer-info",from="fe80::*%<our tang interface>,<peer's yggdrasil address>",restrict`
(sshd matches a link-local client with its `%scope`: a CIDR like
`fe80::/10` never matches, the wildcard does):
it can only print `{"host", "bootId", "uptime", "rebootPending",
"intentAt", "rebooting"}`. The host key is pinned from the peer's clan
openssh var (an assertion refuses a production build without it), the
port is the peer's first sshd port. Addresses, in order: the peer's fixed
tang link-local address on our LAN interface (works with the internet and
every overlay down; vit and som share Dave's LAN), then `<peer>.d`.
Rejected: an unauthenticated endpoint (anyone on the LAN could fake "peer
just booted" and hold our reboot off) and "tang answers" (says up, not
since when).

Trade-offs (Dave's rule; D19 narrowed it, rule 5): if WE are cut
off we probably can't reach the peer either, so we wait the 6 h override
(vit 7 h). A peer-down override reboot needs the other's tang to unlock:
if the LAN itself is what's broken (both see each other down for > 7 h)
and it cut both at the same moment (each saw the other within the
window), som reboots at 6 h and waits in its initrd for vit's tang, vit
reboots at 7 h and waits for som's: both then need `clan-unlock` by hand.
Before part 4 both simply came back when the LAN did. The 30 min/1 h
stagger only prevents the same window, not this. Rule 5 removes it when
the peer was already unreachable more than an hour before our own outage
began.

### Seat warning (vit, som)

`watchdog.seatWarning` (default: mode full and a display manager). When
every other gate passes and a local user session is on seat0 (logind:
Seat=seat0, Remote=no; ssh sessions and agents never count), the tick
starts a 5 min countdown (`countdown`) instead, writes
`selfheal: <host> is unreachable from the network and will reboot in 5:00 — cancel once: ...`
to every terminal (wall) and the session's tty on each tick, and sends a
critical desktop notification to the session's user (notify-send on their
session bus, with a Cancel action; noctalia's notification server
advertises `actions`). A person at the seat may cancel once per incident:

- the notification's "Cancel the reboot" action, or
- `selfheal cancel` in a terminal on the seat (any user, no sudo). It talks
  to `/run/selfheal/cancel.sock`; the socket's service reads the caller's
  pid (SO_PEERCRED) and accepts only a caller in a seat0 session scope with
  Remote=no, or in an `app-*` scope/service of the user manager of a user
  with an active local seat0 session (what niri and the launchers start
  terminals in). ssh, `systemd-run --user` (run-*) and agents' own units
  are refused. Residual: a process of the seat user running in an app-*
  unit (e.g. `systemd-run --user --unit=app-x`, possible over ssh) still
  passes; one cancel costs 30 min, once per incident.

After a cancel it warns again 30 min later (`rearmAfter`); that warning
can't be cancelled, and the reboot follows when its countdown ends. No
session on the seat: no warning, the reboot follows at once.

### Modes

| Machine | Mode | Why |
|---|---|---|
| amy, joy | report | `hyper.selfHeal.roaming`: they roam and go offline on purpose; probes + metrics only |
| nas, cm-pi, bam | full | unattended, or at a site without a person |
| vit, som | full + seat warning + tang peer | Dave's rule: unreachable must reboot, even while used |
| edi, sgp | full | Dave's rule covers every machine that would otherwise lock us out. Both have a provider console, but that needs a person at a browser; the gates (30 min, once a day, never for upstream, mesh only after 2 h) make a wrong reboot of a cloud box cheap, while a missed one costs pocket-id and grafana (edi) or som's IPv4 (sgp) until someone logs in. |

`mode = "repair"` (restart steps, never a reboot) stays available per
machine.

### Commands

| Command | What |
|---|---|
| `selfheal watchdog status [--json]` | state, time cut off, blocking gate, repairs held, warning, last watchdog reboot, action counts |
| `selfheal cancel` | cancel a seat warning once (only from the seat) |
| `selfheal hold <minutes>` | holds the watchdog's repairs AND its reboot (and the deploy guard) |
| `selfheal watchdog tick` | one tick by hand |

Metrics (`/run/selfheal/watchdog.prom`): `selfheal_watchdog_state{state}`,
`selfheal_watchdog_actions_total{action}` (restore, mesh_restart,
uplink_restart, warn, cancel, reboot, rollback; kept across reboots),
`selfheal_watchdog_unreachable_seconds`,
`selfheal_watchdog_last_reboot_timestamp_seconds{kind}`,
`selfheal_watchdog_reboot_blocked{gate}`, `selfheal_watchdog_mode{mode}`.
Alerts (`modules/nixos/monitoring-alerts.nix`): "Watchdog rebooted a cut-off
machine" (critical, for 2 h after it), a watchdog rollback pages as "Deploy
rolled back" (its flag), "Watchdog repaired a machine" and "Mesh daemon
down (reachable)" (warnings, digest), "Watchdog reboot blocked" (warning,
35 min, seat gates excluded).

New clan vars generator: `selfheal-peer-ssh` (shared by vit and som,
prompt-free): run `clan vars generate vit` before their first deploy.

## Part 6: emergency mode

Trigger: on 2026-11-19 a live switch on nas made a mount fail;
local-fs.target's `OnFailure=emergency.target` stopped sshd, zerotier
and dbus, and nas (headless, no remote power) sat at the sulogin prompt
for 15 days. Nothing else here fires: PID 1 keeps petting the hardware
watchdog, the runtime watchdog's and the deploy guard's timers are
stopped with everything else, and boot counting only acts at boot.
Code: `modules/nixos/self-heal/emergency.nix`, `selfheal
emergency-reboot`.

### The countdown

`selfheal-emergency-reboot.service` is wanted by `emergency.target` and
`rescue.target` (no default dependencies: emergency conflicts with
sysinit). It prints on every console (`/proc/consoles`), every minute,
in the last minute every 10 s:

    *** selfheal: nas is in emergency mode: rebooting to the last good system in 10 min; log in (root password) to cancel, or `touch /run/selfheal-hold`

then `systemctl reboot` (forced if that can't be queued). That boots the
default entry: after a live switch the new generation again (clan writes
the boot entry before switching); if it fails the same way at boot, boot
counting (part 3, systemd-boot machines) spends its tries and then boots
the last good entry. Delay: `hyper.selfHeal.emergencyReboot.delay` (600 s).

No countdown and no restart (Dave's rule: deliberate use is left alone):

- **Requested on the kernel command line**: `systemd.unit=emergency.target`,
  `systemd.unit=rescue.target`, `rd.systemd.unit=` either, `emergency`,
  `rd.emergency`, `-b`, `rescue`, `rd.rescue`, `single`, `s`, `S`, `1`.
  The service only prints that it stays off.
- **A root login on the console**: sulogin starts a shell only after the
  right root password; the service sees a process whose parent is
  `sulogin` (polled every second) and cancels for the rest of this boot
  (`/run/selfheal-emergency-cancelled`; emergency mode again in the same
  boot doesn't restart it). Ctrl-D at the password prompt (which runs
  `systemctl default`) is not a login.
- **A hold**: `touch /run/selfheal-hold` (for this boot; works without
  /var mounted), or `selfheal hold <minutes>` (writes the expiry into the
  same file and holds the deploy guard and runtime watchdog too). The
  countdown pauses while held and starts again from the full delay when
  the hold ends (`selfheal release` or `rm /run/selfheal-hold`).

Leaving emergency mode (`systemctl default` in the shell) stops the
service. One console login disables the countdown for the rest of that
boot, also for a later emergency entry. An admin who runs `systemctl
rescue` or isolates `emergency.target` over ssh loses ssh at once and
the machine restarts after the delay: run `selfheal hold <minutes>`
first when doing that on purpose. Known gap: the initrd's own emergency
mode (`rd.emergency`, a failing initrd unit) has no countdown (the unit
lives in stage 2); boot counting doesn't help there either.

Per machine (`hyper.selfHeal.emergencyReboot.enable`, default on
unless `roaming`):

| Machine | Emergency restart | Initrd emergency shell |
|---|---|---|
| bam, sgp, som, vit | on | root's password |
| nas, edi | on | locked: /boot is FAT mounted world-readable (fmask 0022) |
| cm-pi | on | locked (extlinux has no initrd secrets) |
| joy | off (laptop, someone is in front of it) | root's password |
| amy | off (laptop) | locked: /boot world-readable |

### Using emergency mode on purpose

At the boot menu (systemd-boot: `e` on the entry; GRUB: `e`, then the
`linux` line) append `systemd.unit=emergency.target` (`rescue.target`
for rescue mode, `rd.systemd.unit=emergency.target` for the initrd's
shell) and boot. Log in with root's password:

    clan vars get <machine> user-password-root/user-password

(from a worktree of main). The console layout is **US**: on a German
keyboard `y` and `z` are swapped and `-` is on the `ß` key (the
passwords are 4-6 words joined by `-`). `systemctl default` leaves
emergency mode.

On a machine that fell into emergency mode by itself: log in at the
console within the countdown and the restart is off for this boot; over
ssh (if it still runs) `touch /run/selfheal-hold`.

### Initrd emergency shell

The stage-1 (systemd initrd) emergency shell was locked everywhere but
som (`boot.initrd.systemd.emergencyAccess = true` from
`zfs-remote-unlock`: no password at all). Now every machine with initrd
secrets (`boot.loader.supportsInitrdSecrets`: systemd-boot, GRUB) takes
root's password: the clan var's hash file
`user-password-root/user-password-hash` (secret, `neededFor = users`,
on the machine under `/run/user-secrets/`) is an initrd secret
(`boot.initrd.secrets`: the boot loader install on the machine appends
it to the initrd; never in the store or this public repo), and
`selfheal-emergency-access` in the initrd writes it as `/etc/shadow`
before sysinit (and before emergency/rescue.service). som's shell now
asks for the same password (initrd ssh stays key-only). Option
`hyper.selfHeal.initrdEmergencyAccess.{enable,hashFile}`.

The initrd copy sits on the ESP. Where `/boot` is FAT without
`fmask`/`umask=0077` (nas, edi, amy) every local user could read it,
and with it root's hash (the var's file is root-only), so those machines
keep the initrd shell locked (the default checks the mount options).
Follow-up: mount their ESP with `fmask=0077,dmask=0077` (applies at the
next mount) and the default turns the access on. Old generations'
initrds keep their secrets on the ESP until collected. A new machine
whose var isn't generated yet fails its boot loader install: turn the
option off there until it is.

The systemd-boot editor (on by default) still lets anyone at the console
add `init=/bin/sh` or `rd.systemd.debug_shell`: the password guards the
emergency shell, not physical access.

### Test

`checks.x86_64-linux.self-heal-emergency`
(`modules/nixos/self-heal/emergency-test.nix`, 20 s delay, qemu
-no-reboot so a restart ends the VM): a mount failing on the running
system (local-fs.target restarted, as in a switch) -> emergency mode ->
countdown on the serial console -> restart ~20 s later; with
`/run/selfheal-hold` none for 35 s (and `selfheal hold`/`release`
write/remove the file); the root password typed into sulogin on the
serial console cancels it and the shell runs commands;
`systemd.unit=emergency.target` and `single` on the kernel command line:
no countdown, no restart; a systemd-boot VM booted with
`rd.systemd.unit=emergency.target` rejects a wrong password and opens the
initrd shell with the right one.

## Part 8: hangs and slow disks

`modules/nixos/self-heal/hang.nix` (options
`hyper.selfHeal.hang.{enable,timeout,dirtyBytes}`), on for vit only. The
kernel panics when a task has been blocked for `timeout` (10 min) or a CPU
locks up, and a panic reboots after 10 s.

Why the bound: vit rebooted itself on 2026-12-16 and 2026-12-28 in the
middle of a deploy although its disk was healthy. tuned's
throughput-performance profile (only vit runs tuned) lets 40 % of the RAM
pile up as unwritten file data; about 13 GB were waiting when
`switch-to-configuration` called `syncfs()`, which returns only when all of
it is on disk. That took longer than the 120 s the limit was then.

Now writers have to wait once 512 MiB (64 on vit) are unwritten
(`vm.dirty_bytes`).
Data written while a sync runs lengthens it (3.4 times the bound in the
first test run), so vit's disk has to write about 3 MB/s to stay below 10 min: a wide
margin, not a proof. tuned starts after systemd-sysctl and overwrites it, so
the same bound is also in the tuned profiles that tuned-ppd can select.

A disk whose requests the kernel gives up on (timeouts, then I/O errors)
blocks no task, so this rule doesn't fire: part 9.

The other machines have no such rule (`hung_task_panic` = 0, read live
2026-12-28; amy and joy were offline, the repo sets none for them): a slow
disk can't reboot them this way, and a blocked task doesn't either.

After every boot `selfheal boot` looks for a kernel panic in
`/var/lib/systemd/pstore` that happened just before it. The metric
`selfheal_boot_after_panic_timestamp_seconds{reason}` pages as "Machine
rebooted through a kernel panic" for 2 h, by one boot
per panic. It needs a pstore
backend (EFI variables); a machine without one never reports.

## Part 9: root disk errors

`modules/nixos/self-heal/root-errors.nix` (options
`hyper.selfHeal.rootErrors.{enable,grace,peerWait,retryAfter}`), on by default where
the root is ext4 or XFS and unattended reboots are allowed: vit, sgp, cm-pi
(ext4) and bam (XFS). joy (ext4) is a laptop that waits for a passphrase, so
it is off there. ZFS roots are not covered (below).

When the disk returns errors, the journal can't be written, ext4 aborts it
and refuses every write from then on: `emergency_ro` in `/proc/mounts`,
with `errors=continue` (the default, on all three) as with
`errors=remount-ro`. The machine stays up, broken. dm-crypt passes the
errors through.

`selfheal-root-watch` is a small program locked in RAM that looks at the
root every second. When the file system has stopped (ext4: `emergency_ro`
or `shutdown` in the mount options; XFS: fstat fails with EIO) it logs
to the kernel log, waits `grace` (30 s) and panics through sysrq; it sets
`kernel.panic` to 10 where it is 0. cm-pi's kernel has no sysrq: there it
calls reboot(2). Where pstore exists (vit, bam) the next boot reports "root file
system stopped after errors" like any panic (part 8); sgp and cm-pi
have none, so theirs is kept in RAM (part 10).

XFS shuts down when its log can't be written (also on corruption and when
the device goes away), and then refuses reads as well, also of what is in
memory; the mount options show nothing. Programs already running go on as
long as they need no file. At the next mount XFS
replays its log by itself. If that fails, the root isn't mounted and a
person has to run xfs_repair.

Not seen by the watcher, with either file system: a disk that hangs without
errors (part 8, on for vit only), failed reads, and on XFS failed metadata
writes while the log can still be written, which it retries for ever. Nor a
root that stops before the watcher has started.

Only the root counts. bam's data pool (`vault`, raidz2) may lose disks or be
suspended without a restart: a restart would not cure a dead disk, and the
services that don't use the pool keep running. bam boots without a person:
its root has no passphrase, the pool's key is a file on the root, and sshd
and the base system don't wait for the pool (`nofail` mounts and
`hyper.zfsMountGuard.legacyOnly`; without the latter sshd waited for the
import, which has no time limit). NFS and multi-user.target still do.

ZFS roots (som, edi, nas; amy is a laptop): with `failmode=wait`, the default and what som
has, a pool that loses its only disk is suspended: every read and write that
needs the disk waits forever, with no error. The kernel's state is readable
from memory (`/proc/spl/kstat/zfs/<pool>/state` says SUSPENDED). Proposal,
not built: the same watcher with that file as its sign, the same limit and
the same question to the Tang peer. Not `failmode=panic`: it has no limit
and doesn't ask the peer. `zpool clear` could resume a pool whose disk came
back, but the command itself is on that disk.

Why not `errors=panic`: it also fires on a single unreadable metadata
block, and it has no limit. With one such block ext4 otherwise keeps
working, but `e2fsck -p`, which runs before the root is mounted, then asks
for a manual run (seen in a VM). The next boot would then most likely stop
there (not tried): a working machine turned into one that doesn't boot. Data: ext4 has
already stopped writing when the watcher acts, so for the root a restart loses what
staying up would lose too, the data not yet on the disk. It does lose what
is only in memory, and a disk that can still be read might have been copied
off. The restart can also end at a manual fsck, when the errors hit metadata
as above. `emergency_ro` also follows errors that are not the disk's
(corruption).

Limit: `/var/lib/selfheal/root-watch.json` is written when the watcher
starts and closed by a clean stop. After a boot that ended any other way
(also a power cut) the watcher acts only from 24 h of uptime on
(`retryAfter`). A disk that breaks again after each boot thus gets one
restart a day. A disk that doesn't come back at all leaves the machine in
its firmware or initrd: nothing here helps then. `selfheal hold` holds it,
until the next boot only.

On vit it also asks the Tang peer (`bootHealth.tangPeers`): with som down,
vit would stop at its unlock. A silent peer holds the restart for `peerWait`
(1 h) if it answered in the 10 minutes before the failure or later, because the silence may be
vit's own Wi-Fi, which can go down with the disk; one that was silent before
holds it without limit. vit doesn't stop its own Tang first as the boot gate
does: if both restart in the same minute, both can wait at their unlock.

The watcher starts only after its record is on the disk. A disk that fails
before that, or a full one, leaves it off (the unit retries and shows as
failing); no restart comes then.

## Part 10: how the last boot ended

`modules/nixos/self-heal/boot-report.nix`, on every machine. After each boot
`selfheal boot` says how the one before it ended:

| End | Known from | Alert |
|---|---|---|
| planned (deploy, `systemctl reboot`, self-heal's own restart), or `reboot -f` where the log is in RAM | `/var/lib/selfheal/running.json`, closed by the shutdown; or the kernel's last log ends with its restart | none |
| kernel panic, or the root file system stopped (part 9) | the kernel's last log | page, part 8's |
| hardware watchdog, where the hardware tells (AMD; part 2), also after an orderly shutdown | the reset register or the driver's `bootstatus` | digest, "Hardware watchdog ended a hang" |
| power cut, hard reset, hardware watchdog elsewhere | neither; a log would have survived | digest, "Power cut or hard reset" |
| unclean, and no log is known to survive here | neither | page, "Machine went down without a shutdown" |

The kernel's last log is in the EFI variables where there are any. sgp,
cm-pi and edi have none: there 256 KiB of RAM at a fixed address
(`hyper.selfHeal.bootReport.ramLogAddress`) are set aside and ramoops writes
the log into them. RAM outlives a restart if nothing on the way overwrites
it, which no manual promises. So a planned restart leaves a log as well, and
the last planned restart decides (`traceWorks` in
`/var/lib/selfheal/running.json`): if its log came back, an unclean end
without one reads as a power cut, otherwise it pages. A new machine without
EFI variables has no such log until it gets an address.

Why a fixed address: on 2026-12-29 no log came back on any of the three. The
kernel had chosen the place (`reserve_mem` with a 4 KiB alignment), read from
the RAM afterwards:

| Machine | What was in the area after the restart | Now |
|---|---|---|
| sgp | GRUB's font: GRUB fills the RAM from the top, as the kernel does | 0x30000000, 256 MiB below the top |
| edi | the remains of the log, but the area had moved by 8 KiB | 0x170000000 |
| cm-pi | same place, older data of an earlier boot, no log. Most likely it was still in the processor's cache, which the reset drops (not proven) | 0x230000000, written through the RAM's uncached second address (+0x400000000) |

`selfheal-ramoops` fails instead of writing when the area isn't set aside in
the machine's memory map (the provider changed the RAM). On cm-pi it first
writes a few bytes from a process: if the chip refused that inside the
kernel, the next restart would hang. cm-pi's log needs its usual restart,
through the board's reset line; one through the power chip switches the RAM
off. Whether a reset by its hardware watchdog keeps the RAM is not known.

EFI variables keep no log of an orderly restart, so `reboot -f` by hand on
such a machine reads as a power cut too (digest), as does sysrq `b`.

Not reported: an unclean end before the first clean restart after the
deploy (there is no record yet), and a boot that died before `selfheal boot`
ran, if the one before it ended as planned.

The kernel parameter needs one restart to take effect, so the second one is
the first that can leave a log. The same holds after a change of the address.
cm-pi has no hardware clock: `selfheal-boot-stamp` gives the report the right
time once NTP has it.

## Per-machine policy

From the proposal, adjusted by Dave's decisions (2026-11-20).

| Class | Machines | Deploy guard | HW watchdog | Boot counting | Runtime watchdog |
|---|---|---|---|---|---|
| Remote, unattended | nas | yes | yes (iTCO_wdt) | yes, gate on sshd + gateway | full, reboot allowed |
| Always-on desktops | vit, som | yes | yes (iTCO / SP5100) | yes, gate after the unlock: som sshd + gateway, vit sshd (Wi-Fi unproven); restarts only while the other's Tang answers (never both in the same window) | full; on-screen warning with a ~5 min countdown, cancellable once; never both in the same window (mutual tang) |
| Wired/cloud servers | bam, edi, sgp | yes | bam, edi (sgp has none) | no (GRUB) | full: restart steps, reboot when unreachable |
| Home Pi | cm-pi | yes | yes (StarFive) | no (extlinux) | full, reboot allowed |
| Laptops | amy, joy | yes | joy yes; amy off (suspend) | yes, gate on sshd only (they boot offline) | metric only, no actions |

Emergency/rescue mode (part 6): restart after 10 min on every machine but
the laptops; never when requested on the kernel command line, after a
console login, or under a hold.

Binding rules (part 4 implements them): an unreachable machine reboots
whether or not someone uses it (remote sessions never block it); an
upstream-only outage never triggers a reboot; at most one watchdog reboot
per day, none within 30 min of boot, none while a switch runs; vit and som
never reboot within 30 min of each other unless the own outage lasted
longer than a configurable number of hours.

## Tests

`checks.x86_64-linux.self-heal-deploy-guard` (`modules/nixos/self-heal/test.nix`):
systemd-boot VM plus an anchor node; switches like clan; a broken
generation is restored, rolled back and rebooted, then deploys are blocked
until `selfheal clear`; good switches confirmed by the CLI and by the
timer (across a `daemon-reexec`); a pending deploy survives a reboot; a
hold suspends the rollback; an upstream-only outage is confirmed
(how=upstream) without restore or reboot; a unit dead before the switch is
not judged; a hung clan-switch unit gets the restore at the first deadline
and the rollback only after maxExtend; a broken state dir does not block
the switch.

`checks.x86_64-linux.self-heal-hardware-watchdog`
(`modules/nixos/self-heal/hardware-watchdog-test.nix`): a VM with a
virtual i6300esb; systemd arms it with 30 s, and a PID 1 frozen with
ptrace gets the VM reset 15-50 s later (25 s measured; earlier would be a
panic, not the watchdog). A kernel that stands still in its own restart is
reset with `restartDriver`, and the next boot reports it. Mutation check
(module off, reset subtest only, 90 s wait): the reset never comes and the subtest fails.

`checks.x86_64-linux.self-heal-net-watchdog`
(`modules/nixos/self-heal/watchdog-test.nix`): router + upstream nodes,
ticks by hand with a fake clock (`watchdog.testClockFile`). (a) upstream
outage (the router drops the anchor and the internet probe) for 2 simulated
hours: state upstream, no action. (h) the router dead but a LAN neighbour
answers: upstream, also through a bridged uplink (node brh); our own link
dead: link, uplink restart after 5 min; brh's NIC wedged while a local
container on its bridge still answers ff02::1: link. (j) no default route
while the tang peer answers on the LAN: link.
(b) stopped sshd + mesh stand-in are restarted on the 2nd bad tick; a mesh
stand-in that stays dead while the anchor answers is "degraded" for 2 h,
never a reboot; an unrestartable sshd reboots once (an ssh session open
meanwhile), then the boot grace and the daily cap block. (f) a running
clan-switch unit and `selfheal hold` hold repairs and the reboot; a switch
older than switchHungAfter doesn't (event switch-hung once). (g) the
mesh state: mesh restarts, counted only after meshRebootAfter and two
restarts. (c) a tty login on seat0: countdown, `selfheal cancel` over ssh
and from the seat user's manager over ssh refused, from the seat accepted
once, the re-armed warning refuses it, then the reboot. (d) tang peer:
handshake tick, down -> refused, back but just booted -> refused even after
7 h, down after 6 h -> reboot; the forced command answers peer-info only.
The peers query each other over their eth1 link-local addresses with
`from="fe80::*"`, the path vit and som use.
(i) both peers cut off at once and ticked concurrently: never both
"rebooted" in any round, exactly one goes, the other waits for the peer-down
override (+60 min for the later name). (k) D19: the peer seen, then gone 2 h
before peera's outage: `peer-unseen` at 6/7/8/24 h, never a reboot; no
history (first boot): the same; the peer answering during the outage and
gone again: the reboot. Unit tests of the gate (check
`self-heal-peer-gate`, `modules/nixos/self-heal/selfheal_test.py`): window
edges, one-boot uptime vs cross-boot wall clock, NTP steps, a future
stamp, no record, the record across our reboot, a reboot and a one-tick
flap mid-outage (no lockout), the refresh rate.
(e) roaming laptop: report only.

`checks.x86_64-linux.self-heal-boot-report`
(`modules/nixos/self-heal/boot-report-test.nix`): a VM without EFI variables:
planned restarts are silent, a stopped root is reported with and without
sysrq, a reset is called a power cut.

`checks.x86_64-linux.self-heal-hang` (`modules/nixos/self-heal/hang-test.nix`):
an encrypted disk throttled to 4 MB/s; the bound survives tuned, a sync
behind busy writers ends well below the limit, a disk that answers nothing
panics the VM and the next boot reports it, once.

`checks.x86_64-linux.self-heal-root-errors`
(`modules/nixos/self-heal/root-errors-test.nix`): the root on LUKS over a
device that starts to fail every request: restart and report; no second
restart before `retryAfter`, then one; at once again after a clean end; not
under a hold. `self-heal-root-errors-xfs`: the first two of these with
bam's layout, an XFS root beside an encrypted raidz2 pool: sshd is up while
the import still tries, a degraded and then a suspended pool restart nothing,
a failed root does, and the pool is back after the boot with one disk gone.
