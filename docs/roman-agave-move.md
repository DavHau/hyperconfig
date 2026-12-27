# Roman's Agave: from the hosted instance to som

Dave (2026-12-27): Roman's hosted Agave (instance 18,
`roman.hosted.agave.technology`) moves to a self-hosted one on som, the
space `agave-roman` at https://agave-roman.davhau.com, with everything it
can do today; afterwards a key rotation shuts the old one out completely.

## Access of the new instance

Its own fresh keys (som's vars `space-agave-roman-*`), admitted next to
the hosted instance's until the rotation. Its egress is Mullvad, without
an address of its own, so nothing is opened for an address:

- Roman's computers (`roman` = his nas slot, `computer-a` = his laptop):
  root through the tunnels they dial out to it.
- His account in the nas slot: through that tunnel, then the slot's sshd
  on loopback (`from="127.0.0.1,::1"`, `machines/nas/roman-agent-ssh-keys.nix`).
- Both site routers, both Home Assistants, ESPHome devices, edi's zt-eu
  member API: from the slot, as before (`ProxyJump roman`). Routers and
  SSH add-ons admit its tenant key (`apps.site-routers-apply.nix`,
  `home-assistant/hosts.nix`).

## Order

1. The space is up, its vars are generated, this change is deployed (nas;
   `nix run .#site-routers-apply`; `nix run .#home-assistant-apply`).
2. Both computers get a second tunnel (deployed by the old instance).
3. Rehearsal copy, full access test from the new one.
4. Both computers show in the new one: freeze the old one, final copy,
   access test, new address for Roman.
5. A week of use.
6. Rotation: old keys removed everywhere, values replaced, refusal proven,
   old instance stopped. It counts as done only once the laptop has it too.
7. Deleting the old instance and its backups: Dave's decision.

## Status

| Step | State |
|---|---|
| audit, dry runs | done 2026-12-27 |
| new keys admitted (no-op until the vars exist) | prepared |
| hosted keys and address removed | prepared, lands in step 6 only |
