# hyperconfig

Dave's clan-based NixOS fleet. Before exploring, read
`skills/hyperconfig-map/SKILL.md` (where things live, `nix eval`
one-liners, recipes, and the Mechanisms index: which module owns each
concern; grep its `references/map-*.md` for machines, modules, options
and generators). Before adding a module, option, generator, id or port,
read `CONVENTIONS.md` (extend vs create, naming, registries);
`checks.x86_64-linux.hygiene` enforces it. After adding, moving or
renaming a module, run `nix run .#repo-map` and commit the regenerated
maps.

Two agents change and deploy this fleet: Dave's Agave and Hermes' infra
agent. Before any deploy, reboot or change of secrets, read
`skills/fleet-deploy/SKILL.md` (GitHub's main is the one truth; laptops
never rebooted; vit and som never down together; som last; secrets only
through clan vars). Agave reads both skills from `.omp/skills`.

## People

### dave
- Name: Dave
- Knows a lot about computers; owns this fleet.
