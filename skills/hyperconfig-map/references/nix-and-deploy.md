# Nix settings, binary caches, checks, deploy

## Nix settings
- Fleet defaults: `modules/nixos/common.nix` (max-jobs, features) and
  `nix.nix`, `nix-*.nix` in modules/nixos (gc, sandbox-strict on som,
  parallel-downloads, ssh client, registry). clan's own defaults come from
  clan-core (`nixosModules/clanCore/nix-settings.nix`).
- Who sets a nix setting: `nix eval --json .#nixosConfigurations.<m>.options.nix.settings --apply 'o: map (d: d.file) (builtins.filter (d: d.value ? <key>) o.definitionsWithLocations)'`.

## Binary caches: `modules/clan/nix-cache/default.nix` (clan service)
- `roles.server` (amy som vit bam): serves the store signed with the
  per-machine key `nix-cache-<instance>`.
- `roles.client` (all): local **ncro** proxy on 127.0.0.1:37515 as first
  substituter: `services.ncro.settings.upstreams` (peers priority 5,
  `narinfo_timeout = "1s"`; public caches priority 20),
  `cache.mass_query.per_upstream_max_inflight = 64`,
  `max_concurrent_races = 256`, `upstream_cooldown = "60s"`, fallback
  cache.nixos.org; `nix.settings.connect-timeout = lib.mkOverride 90 15`.
- Inventory instance `nix-cache` in nixosConfigurations.nix; ncro input
  `inputs.ncro` (flake.nix).
- Remote builders: `modules/clan/remote-building/` (som builds for amy).

## Checks
- `flake.checks.x86_64-linux` in `flake.nix`: toplevels (amy bam cm-pi
  nas, built), `eval-<m>` (som vit edi sgp joy installer: drvPath only,
  builds nothing), VM/container tests (list: `references/map-machines.md` "Flake checks"),
  `repo-map` (this skill's maps are fresh), `hygiene` (CONVENTIONS.md
  lint against `tools/hygiene/baseline.txt`). `nix flake check --no-build`
  evaluates all (~1.5 min). Run one VM/container test only for module logic.
- A VM test fails in one subtest: repeat that alone with its setup,
  `remote-check LOG COMMIT <check>.only.<section>` (section = the subtest's
  name as a slug; list: `nix eval .#checks.x86_64-linux.<check>.only --apply
  builtins.attrNames`). It ends with `exit=partial`, never counts as the
  check: run the whole check once at the end (`hyperhermes/lib/vm-test/`).

## Deploy (never from a subagent unless told)
- `clan machines update <m> --target-host root@<m>.d --build-host localhost`
  with the system wrapper `/run/current-system/sw/bin/clan`; builds and
  switches. `inventory.machines.<m>.deploy` in nixosConfigurations.nix.

## Nightly nixpkgs bump: `modules/nixos/infra-space/nixpkgs-bump.nix`
Timer + skill `nixpkgs-bump/SKILL.md` (any file may change; two
independent reviews, the lock check, never deploys); lock-integrity
guard `nixpkgs-bump/guard.sh` (nixpkgs/searxng on their branch, real
narHash, no other input's source changed unless a commit names it), its
test `nixpkgs-bump/guard-test.nix` (`checks...nixpkgs-bump-guard`);
no-overlap `nixpkgs-bump/busy.sh` (`checks...nixpkgs-bump-busy`); the
eval gate `nixpkgs-bump-eval` (one nix process per attribute: a single
`nix flake check` OOMs som). Start one by hand: `systemctl start
--no-block nixpkgs-bump.service` in the guest (`touch
~/nixpkgs-bump/dry-run` first for a run that pushes nothing).


## Security nights: `modules/nixos/infra-space/security-jobs.nix`
Three agent jobs on the bump's runner (`agent-job.nix`), as `infra`
(same rights as the interactive agent), one skill
`security-jobs/SKILL.md` (`security-night`, the prompt's `JOB=`):
`cve-watch` (daily 02:30 +07), `hygiene-report` (Sat 03:30 +07),
`security-audit` (Sun 03:30 +07). Each waits for the bump (After=, its
lock); they share `/run/agent-jobs/security.lock`. They decide and act
themselves (fix + land + deploy via `deploy-parallel.sh`, disable, or
ignore) and file one `decision notice` per fixed/stopped/broken thing.
Helpers on PATH: `sec-collect inventory|exposure|snapshot DIR`
(`security-jobs/collect.sh`, fleet ssh, read-only), `sec-cve-feeds`
(NVD + GHSA + the repos in `watchlist.json`). Notes across nights:
`~/security-night/notes.md`. Package CVE fixes:
`modules/nixos/security-fixes/overlays.nix` (+ `.patch` files),
applied fleet-wide by `security-fixes.nix`, in container slots by
`security-fixes/slot.nix` (its owner's rebuild), in spaces' guests by
`spaces/host.nix`. Kernel fixes nixpkgs
lacks: input `nixpkgs-kernel` (`security-fixes/kernel.nix`), moved nightly by
`nixpkgs-bump-kernel` (the bump's; `nixpkgs-bump-kernel master` for a fix no
channel has yet).

## Weekly reviews: `modules/nixos/infra-space/review-jobs.nix`
Three agent jobs on the same runner (`agent-job.nix`), as `infra`, one
skill `review-jobs/SKILL.md` (`weekly-review`, the prompt's `JOB=`):
`process-review` (Mon 03:30 +07: the infra agent's own pipeline),
`tool-health` (Tue: every som agent's tools and harness efficiency;
other people's agents in aggregate only), `build-perf` (Wed: evals,
builds, checks; one eval at a time through `nixpkgs-bump-nix`). After
the bump and cve-watch (After=, their locks); they share
`/run/agent-jobs/review.lock`; deploys through `deploy-parallel.sh`
(the fleet deploy lock). They fix and deploy themselves, file one
`decision notice` per change, keep `~/<job>/notes.md`. Helper
`agent-stats` (`review-jobs/agent_stats.py`): read-only state.db
numbers; on som `ssh som.d python3 - --som < $(command -v agent-stats)`.

## Failed jobs repaired: `modules/nixos/infra-space/job-doctor.nix`
Detector `job-doctor-scan` (`job-doctor/jobdoctor.py`, tested at build):
the guest's failed units, stale recurring tasks (edi's
`recurring-json`), Dave's own agents' hermes cron jobs on som
(`infraSpace.jobDoctor.cronHomes`, read-only over ssh). Trigger
`job-doctor-trigger` (every agent job's OnFailure= + every 15 min;
new failures only, 30 min gap, 4/day, never its own units; state
`~/job-doctor/trigger-state.json`) starts the agent job `job-doctor`
(also daily 07:00 +07), skill `job-doctor/SKILL.md`: diagnose, fix or
re-run, verify, `decision notice --source job-doctor --about <job>`;
the brief then drops that job's raw failure line. Notes
`~/job-doctor/notes.md`.
