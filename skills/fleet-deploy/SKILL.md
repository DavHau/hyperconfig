---
name: fleet-deploy
description: "Use before any deploy or reboot of a hyperconfig machine. Rules, steps."
---

# Deploying hyperconfig (both deployers)

Two agents change and deploy this fleet side by side: Dave's Agave
(agave.davhau.com) and Hermes' infra agent. Both follow these rules;
the machines enforce the important ones themselves. Design and
background: `docs/agave.md` ("Two deployers").

## The rules

1. **GitHub's `main` is the one truth.** Only a commit that is on
   `github.com:DavHau/hyperconfig` main is ever deployed. Never deploy
   a working tree, a branch or an unpushed commit: every machine's
   `fleet-deploy-guard` refuses it.
2. **Never force-push main, never rewrite pushed history.** Dave may
   force-push main himself now and then; see "After a force-push".
3. **One way to deploy.**
   - Agave: `agave-recipes deploy --machine <m>` (or `clan machines
     update <m>...`, the same thing). It pushes your committed work to
     main first (a fast-forward), then deploys main through
     `auto-deploy`, the tool Hermes' nightly deploy runs: same reboot
     rules, same checks. Give the eval cell `timeout: 3600`.
   - Hermes: `deploy-parallel.sh` / `auto-deploy` (its skills).
   - Never `nixos-rebuild`, `switch-to-configuration` or a bare
     `clan machines update` from elsewhere: the guard refuses a system
     no deploy claimed.
   - Never restart a machine yourself (by hand, `agave-recipes restart`,
     a power action): the deploy decides restarts by the rules below. A
     machine that needs one and did not get it: tell Dave.
4. **Laptops (`amy`, `joy`) are never rebooted** by a deploy or by you:
   their disks ask Dave for a passphrase at boot. They are only switched;
   a new kernel shows "Restart Needed" in Dave's taskbar and he reboots.
   When a live switch is refused (it would cut the network or change
   mounts), the deploy sets main as the laptop's next start instead and
   changes nothing else: tell Dave in one line that a restart brings it.
5. **Servers whose kernel, initrd, kernel modules (NVIDIA on vit) or
   kernel parameters change are rebooted, never live-switched.** The
   deploy does that itself, one machine at a time, only when the
   machine's disk unlocks on its own.
6. **`vit` and `som` unlock each other's disks (Tang): never both down.**
   The deploy refuses to reboot one while the other has a reboot pending
   or is being deployed by the other agent.
7. **`som` last, and alone.** som hosts Agave and Hermes; its switch or
   reboot restarts both (Agave's deploy of som runs detached: it starts
   at once, its verdict is collected after the restart). Deploy the other machines first, then som in a deploy of its
   own (`--machine som`; som anywhere but last in a deploy is refused);
   never put work after som in the same turn.
8. **cm-pi** is cross-built (hours). Deploy it only when Dave asks or
   when its system is already built.
9. **Never print a secret.** You can decrypt every var, and your replies
   and tool output leave this machine. Use `clan vars get` only to pipe a
   value where it is needed, never to show it.
10. **Secrets only through clan vars.** `clan vars generate|set|get`
   (the `clan` on your PATH keeps the encrypted store,
   github.com:DavHau/hyperconfig-secrets at `~/clan-secrets`, level with
   GitHub). Never copy, paste, print or hand-place a secret file. A new
   prompt-free generator: generate it before the deploy, commit its
   public files with your change.

## What a deploy answers

Per machine, from `auto-deploy` (the platform shows the same):

| outcome | meaning | what you do |
|---|---|---|
| `done` | switched (or rebooted) to main | nothing |
| `already runs this main or a newer one` | that machine already has it (the other agent or the nightly deploy was first); nothing was touched | nothing: it is fine |
| `is being deployed by another deployer` | Hermes holds it right now | the deploy waits up to 1 h, then fails: try later |
| `REBOOT-NEEDED-MANUAL` | needs a reboot but would wait for a passphrase, its Tang peer is busy, or this very main failed to boot there before | tell Dave; never force; a main that failed to boot: fix forward (a new commit) |
| `RESTART-PENDING` | a laptop that can't take the change while it runs: main is its next start, it runs the old system until then | tell Dave: restart it when it suits |
| `held: a laptop ...` | the same, but main is not confirmed as its next start | tell Dave it is held and why; never say a restart brings it |
| `exit 4/5/6/9` | not back / other generation / new failed units / corrupt store | read the log, fix forward (a new commit), deploy again |

Never retry the same failing change unchanged; never work around the
guard. A machine's own state: `ssh <m> fleet-deploy-guard status`.

## Working on the repository

- Agave syncs this working copy with GitHub's main every 2 minutes and
  before each message (also while a card of yours waits for Dave): it
  merges, never rebases, and pushes without force. Hermes pushes to the same main (fast-forward only), and the
  nightly bumps push there too. A conflict Agave can't merge waits for
  you: resolve it, commit, and the next sync pushes.
- Commit messages: `<area>: <what>` (<= ~60 chars), why in the body.
- Read `skills/hyperconfig-map/SKILL.md` before exploring and
  `CONVENTIONS.md` before adding a module, option, generator, id or port.
  Run `nix run .#repo-map` after adding or moving a module and commit
  the maps.

## After a force-push

When Dave force-pushes main, every GitHub connection of this working
copy fails for a moment with "main was force-pushed": a helper
(`agave-fleet-follow-main`) moves the working copy onto the new main
with your own commits on top, and keeps the old state at
`refs/agave/before-force-push`. If your commits conflict with the new
main, the note in that error says so: rebase them yourself
(`git rebase --onto remote/main <old main> HEAD`, the old main is in
the note), then `rm ~/.cache/agave-fleet-gate/force-pushed`. Never push
the old main's commits back.

## After a merge (commits others pushed)

When the platform tells you "Commits made in the repository ... were
merged into the fleet", those commits came from Hermes or Dave, not
from you. **Hermes ships main to every machine itself**: its nightly
`auto-deploy` (04:30 Asia/Bangkok) and its interactive deploys deploy
whatever is on main, its own commits and the nightly bumps' included.
So:

- Tell Dave in one sentence what changed. Do **not** offer to deploy
  it, and never open a `confirm_action` for it on your own.
- When you do consider an offer of your own (a fix Dave waits for that
  the nightly deploy would only bring tomorrow), first run
  `agave-fleet-behind` (a few minutes: it evaluates main for each
  machine): it compares main's system with what each machine runs and
  lists `behind`, `reboot-pending` and `unknown` (offline; asleep
  laptops always are) machines. Offer only those; an `up-to-date`
  machine needs nothing.
- **Dave asks for a deploy: deploy exactly the machines he names**,
  never second-guess the list. The deploy itself answers `already runs
  this main or a newer one, nothing changed` for a machine that needs
  nothing.
- Your own commits: you deploy them yourself, as before (rule 3,
  `confirm_action` first).
- A card you opened earlier may be stale by the time Dave answers:
  deploying it is still safe (machines that have it answer as above and
  are not touched). Say so plainly, never retry.
- A repair that must re-run the same system on a machine (activation
  after a hand change, after a self-heal rollback): `AUTO_DEPLOY_FORCE=1
  clan machines update <m>`, only when Dave asks for it.

## Reaching a machine

`ssh <machine>` (som, vit, bam, nas, edi, sgp, cm-pi, amy, joy): you are
root there, through the machine's tunnel. A machine whose tunnel is not
connected right now (asleep laptop, rebooting server, the minutes after
som rebooted) answers `<m>: not connected to Agave right now (its
tunnel is down)`: it is offline, not misnamed; try again later. Root's
shell is fish: run scripts as `ssh <m> bash -s < script`. Changes go
through the repo and a deploy, never by hand on the machine (the next
deploy would undo them).
