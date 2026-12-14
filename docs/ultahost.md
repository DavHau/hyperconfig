# sgp's provider account (UltaHost)

sgp is a VPS at UltaHost (public IPv4 38.89.142.76). This page is how the
fleet changes provider-side settings of it, reverse DNS first, without the
owner's hands. Module: `modules/nixos/ultahost-account.nix` (imported by
sgp, installs nothing there).

## What UltaHost offers (researched 2026-12-14)

- Client area: WHMCS (Lagom theme) at https://bill.ultahost.com. VPS
  management lives inside the service page (no separate Virtualizor /
  SolusVM panel); the module is UltaHost's own.
- Reverse DNS: self-service. The client area ships a "Manage RDNS" form
  ("Create RDNS Entry", fields "Enter IP:" and "Enter PTR Record:") on the
  service's IP Addresses page, with the note "First point the name to the
  address (an A record at your DNS), then save it here." The official VPS
  FAQ (https://ultahost.com/vps-hosting) names that page for the port-25
  unlock, whose conditions include a forward-confirmed PTR. Seen only as
  UI strings on the public login page, not yet on this account.
- Client API (https://api.ultahost.com/, `x-api-key`): no reverse-DNS or IP
  action at all. Keys are "Read Only" or "Read & Write" (orders, payments,
  payment methods, cancel/reinstall, account password, 2FA), with one IP
  allowlist for all keys of the account. Too powerful for a PTR and still
  unable to set it, so the fleet holds no API key.
- Sub-users (WHMCS 8 user management, docs.whmcs.com 9-1 "Users and client
  accounts"): the owner invites an email address with chosen permissions;
  the invite link is one-time and valid 7 days; each user can turn on its
  own TOTP. UltaHost KB: account-management/user-management.

## The credential

A client-area sub-user of the owner's account:

- login `infra+ultahost@agents.davhau.com` (a +tag address of the infra
  agent's mailbox, also registered as a mailgate alias; invite and
  notification mails land in its quarantine),
- password made by the generator (random, 36 characters), stored only in
  the encrypted clan vars (`ultahost-account/password`, sgp, deploy =
  false: on no machine; decryptable by the infra-space instances on som
  and amy only). Infra-space reads it with `clan vars get sgp
  ultahost-account/password` at run time; it is never printed.
- permissions, ticked by the owner: View Products & Services, View & Modify
  Product Passwords (WHMCS gates module actions such as the RDNS form
  behind it), View & Open Support Tickets (the fallback below). Nothing
  else: no orders, invoices, profile, contacts, single sign-on, domains.

Residual risk, and why it is accepted: View & Modify Product Passwords
probably also covers the VPS's other module buttons (reboot, reinstall,
root password reset, the stored root password), so the login could wipe
or take over sgp. Its only holders, the infra-space instances, already
hold root and every secret of sgp through deploys: the login adds an
availability risk, no new access. It cannot buy, pay, cancel or change the
owner's profile. A ticket can ask support for anything, so tickets are
written only about reverse DNS of the fleet's own addresses.

Rules for every use:

- RDNS form and rDNS tickets only. Never reinstall, reset or view the root
  password, reboot, or open any other module action.
- Never create, view or rotate an API key. If a sub-user can reach the
  API-key page (checked at the first login), stop and tell the owner at
  once: he removes the user or the permission.
- If View Products & Services alone turns out to reach the RDNS form, the
  owner unticks the other two.
- Type the password only into a page whose `location.origin`, after all
  redirects, is exactly `https://bill.ultahost.com`; the driver checks it
  right before each `Input.insertText` and aborts otherwise. No CDP message
  logging, tracing or screenshots while the password field is filled.

No TOTP on it, a trade-off: TOTP would protect against a captured password
(a typed secret can leak through a lookalike page or a driver log), not
against the encrypted store. The origin check above is the guard against
capture; TOTP would add a second secret file and a code generator to the
procedure for that one case. Add it (a second deploy = false file
`totp-seed`, captured at the first login) if the login is ever used
unattended.

Password reset mails go to `infra+ultahost@`, which only the infra agent
and the owner (mailgate owner page) can read.

Revocation: the owner removes the user in User Management; then the fleet
drops the import from `machines/sgp/configuration.nix`, the module, and
the var (`vars/per-machine/sgp/ultahost-account`, the encrypted store's
copy), and re-runs repo-map. Rotation: never regenerate the var on its own
(the stored copy would no longer match the login and lock the fleet out);
to rotate, log in with the current password, change it in Security
Settings to a new value set with `clan vars set sgp
ultahost-account/password` in the same run, or have the owner delete and
re-invite the user after a `--regenerate`.

## Setup (once)

1. Owner, in https://bill.ultahost.com: name at the top right -> User
   Management -> Invite New User -> email `infra+ultahost@agents.davhau.com`
   -> Choose Permissions -> tick the three above -> Send Invite.
2. Orchestrator (infra), within 7 days, and only after the owner said he
   sent the invite (the link is a bearer token: whoever opens it can
   attach any account): `mailgate quarantine`, the entry to
   `infra+ultahost@` whose sender passed DMARC for ultahost.com;
   `mailgate quarantine open-link <id> <n>` for the link whose host is
   exactly `bill.ultahost.com` over https. Open it in a temporary Chromium
   (skill `temporary-chromium`: disposable profile under `$TMPDIR`, CDP
   over `--remote-debugging-pipe`, URL passed over the pipe, incognito). In
   the Register box: First Name `Infra`, Last Name `Fleet`, email the
   login, password from `clan vars get sgp ultahost-account/password`
   (read into a variable in the driver, typed through CDP
   `Input.insertText` after the origin check, never in arguments, logs or
   tool output), tick the terms box if shown, submit. Report only the
   screen state (account page reached or the error text). Then check
   whether the API-key page is reachable (rule above).

## Set or check a PTR

Only PTRs of the fleet's own addresses at UltaHost (today 38.89.142.76),
only to a name whose A record already points back to that address.

1. `dig +short A <name> @1.1.1.1` must print the address (forward first,
   as the world sees it, not the local resolver).
2. Temporary Chromium as above, https://bill.ultahost.com/login: email and
   password from the var (same handling and origin check). Services -> My
   Services -> the VPS (38.89.142.76) -> Manage -> IP Addresses -> Manage
   RDNS -> Create RDNS Entry (or edit the existing one): IP `38.89.142.76`,
   PTR `mail.agents.davhau.com` -> save. Read back the RDNS Entries table.
3. Verify from outside: `getent hosts 38.89.142.76` and `dig +short -x
   38.89.142.76 @1.1.1.1` print `mail.agents.davhau.com` (UltaHost serves
   the reverse zone itself: SOA ns1.ultahost.com); then the
   deliverability check in `docs/agent-mail.md`.
4. If the form is missing or denied ("You do not have the required
   permissions" names the missing one): open a ticket instead (Support ->
   Open Ticket, related service the VPS): "Please set the reverse DNS
   (PTR) of 38.89.142.76 to mail.agents.davhau.com. The A record
   mail.agents.davhau.com -> 38.89.142.76 is in place." Write the outcome
   here.

## Status

| Step | State |
|---|---|
| Research, credential choice, var `ultahost-account` generated | done |
| Owner invites `infra+ultahost@agents.davhau.com` | waits on the owner |
| Invite accepted, PTR 38.89.142.76 -> mail.agents.davhau.com set and verified | after the invite |
