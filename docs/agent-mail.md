# Agent mail: addresses and sending

Status of the agents' mail (hyperhermes `modules/mail`, configured in
`machines/som/exposure.nix`). Design and threat model: the header of
`hyperhermes/modules/mail/default.nix`.

## Goal

- Addresses without the word "agent": `<address>@davhau.com`, per-agent
  local parts (`agents.<a>.mail.addresses`, first = primary), +tags on
  every address; the old `<agent>@agents.davhau.com` keeps receiving.
- Agents send and reply (`mailgate send`, `mailgate reply <id>`), DKIM-signed,
  within caps, every message listed on the owner page.

## Status

| Step | State |
|---|---|
| Domain list, per-agent addresses, reserved local parts; davhau.com accepted | landed |
| Sending from `<agent>@agents.davhau.com` (submission, DKIM, caps, Sent, owner page, egress via sgp) | this change |
| DKIM key var `mailgate-dkim-agents-davhau-com` generated, DNS published | after landing (parent) |
| PTR 38.89.142.76 -> mail.agents.davhau.com | waits on the owner inviting the fleet's UltaHost sub-user (`docs/ultahost.md`) |
| Deliverability check | after the PTR (steps below) |
| davhau.com as primary (MX moved to som, owner's forwards kept) | planned, steps below |
| Per-agent address names (e.g. dave-hermes) | waits on the owner's choice |

## Facts

- 38.89.142.76 (sgp, the address the MX and the outgoing mail use) has no
  PTR. Without one, Gmail, mail.com and Porkbun's own forwarders refuse or
  defer mail from it ("cannot find your reverse hostname"). The PTR is
  set at sgp's provider, in its client area's RDNS form, by the fleet's
  own sub-user there (`docs/ultahost.md`).
- sgp may open 25/tcp out (checked to Gmail, Yahoo, Outlook).
- davhau.com today: MX fwd1/fwd2.porkbun.com (Porkbun email forwarding),
  SPF `v=spf1 mx include:_spf.google.com include:_spf.porkbun.com ~all`,
  no DMARC record. Porkbun forwards (4 of 20): ai-subs@, bot@, info@,
  need-more-ram@ (targets on Gmail, Proton, clan.lol). Porkbun forwarding
  has no catch-all and 20 forwards per domain: it cannot carry per-agent
  addresses with +tags, so davhau.com's MX moves to som (owner agreed).

## davhau.com cut-over (later change)

Order matters: the owner's addresses must work on som before the MX moves.

1. PTR in place and outgoing mail from agents.davhau.com proven delivered
   (deliverability check below).
2. On som: Stalwart forwards the owner's addresses (the Porkbun list above,
   read again from Porkbun's API right before) to the same targets, with
   SRS for the envelope (SPF passes at Gmail) and the original DKIM kept;
   mailgate's `reservedLocalParts` stay refused for agents. Test mails to
   every forward, sent to som directly (`swaks --server mail.agents.davhau.com
   --to info@davhau.com`), arrive at each target.
3. davhau.com: DKIM key (selector `mailgate`) published, SPF gains
   `ip4:38.89.142.76` while keeping the google and porkbun includes;
   DMARC only `p=none` at first (nothing stricter than today).
4. Lower the davhau.com MX TTL to 300 a day before; then MX ->
   `10 mail.agents.davhau.com`, and `services.hyperhermes.mail.domain =
   "davhau.com"` with agents.davhau.com in `aliasDomains`.
5. Watch: mail to each forward and to an agent arrives; Porkbun forwards
   can stay defined (unused) for the rollback.

Rollback: MX back to `10 fwd1.porkbun.com` and `20 fwd2.porkbun.com`
(porkbun-records or the Porkbun UI), and `mail.domain` back to
agents.davhau.com. Porkbun's forwards are untouched by the cut-over, so
they work again as soon as the MX TTL runs out.

## Deliverability check (after the PTR and the DKIM record exist)

1. `dig +short -x 38.89.142.76` = `mail.agents.davhau.com.`;
   `dig +short TXT mailgate._domainkey.agents.davhau.com` holds the key;
   `dig +short TXT agents.davhau.com` = `v=spf1 ip4:38.89.142.76 -all`.
2. As an agent on som: `mailgate send --to <mail-tester address> --subject
   test --body "deliverability test"` (address from https://www.mail-tester.com),
   then read the score; also one mail to the owner's Gmail.
3. In Gmail "Show original": SPF pass (38.89.142.76), DKIM pass
   (d=agents.davhau.com), DMARC pass.
4. `journalctl -u stalwart | grep -i 'delivery'` on som shows 250 from the
   remote MX; nothing stuck in the queue.
