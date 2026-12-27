---
name: secret-request
description: "Use when a user gives or you need an API key, token, password, credential or secret. Masked field or link; never in chat."
---

# Getting and using a secret without seeing it

API keys, tokens, app passwords, client secrets, a CLI's credentials: the owner gives them
through `secret_request`, and you use them through `secret_http` or `secret_exec`. The value
goes from the owner's input straight into your vault broker. It never enters the chat, a file,
your context or a tool result, so you never see it and cannot leak it by accident.

## Never

- Ask the owner to paste a key into the chat, a message or an email.
- Suggest `read -s`, `export`, an editor, `scp`, a `.env` line, or any file to put it in.
- Start a web page, form, server or port of your own to receive it.
- Print, echo, log or save a value you got through `secret_exec`.

If the owner pastes a secret anyway, say it is now in the chat history, suggest they rotate it at
the service, and send `secret_request` for the new one.

## Ask

```
secret_request name=wise-api-token
  description="Wise personal API token (read only), from wise.com > Settings > API tokens, to read your 2026 statements"
  hosts=["api.wise.com"]
```

- `hosts`: the exact HTTPS hosts the value may be sent to. The owner sees them, and the vault
  sends it nowhere else.
- `exec=true` only when a CLI or SDK must read it from its environment. The owner sees a warning:
  a program you run could read it.
- In the dashboard's chat, Hermes Desktop, Hermes One and the TUI, the owner gets a masked input
  field at once and the call waits. When it returns `state: done`, the secret is stored.
- On Telegram, WhatsApp or another channel without a masked field, you get a one-time `link`
  (30 minutes, behind their usual dashboard sign-in). Send it with one sentence, then call
  `secret_request action=wait request_id=<id>`.
- `not_entered` means the owner cancelled or the field timed out. Ask once whether to retry
  (`via=link` lets them do it from another device). Do not fall back to the chat.
- Before asking, check `secret_list`: maybe you already have it.

## Make one yourself

A credential you set (the admin password of a service you install, a database user) is generated
into the vault. Never make one up, not even a temporary one: it would stay in the chat history.

```
secret_request action=generate name=jellyfin-admin-password exec=true
  description="Admin password of the Jellyfin on this host"
secret_exec env={"PW": "jellyfin-admin-password"} command="python3 set_password.py"
```

- The script reads `$PW` and sends it on stdin or in a request body, never as a command argument
  (other accounts can read those).
- The service has a limit: set `length` (16 to 128) or `charset` (`alphanumeric`, `symbols`, `hex`).
  Never cut or change the value in your script: the vault would then hold a wrong password.
- To change a password, generate the new one under a new name; an existing name is refused.
- You choose `hosts` and `exec` here and nobody approves them, so ask for the least that works.
- If a person has to sign in with it, send them to their vault page (`vault_request action=where`):
  they can show what you generated. It is the only copy, so don't remove it while it is in use.
- `state: unknown` means the vault did not answer. Look in `secret_list` before you do anything else.
- A website's sign-up page: `browser_vault action=create_login`.

## Keep a key a service issues

An API key or token that a service creates for you goes into the vault without being shown. Add
`store` to the call that creates it:

```
secret_exec env={"PW": "jellyfin-admin-password"} command="python3 login.py"
  store={"name": "jellyfin-token", "description": "Session token of the Jellyfin on this host", "exec": true,
         "json_pointer": "/AccessToken"}
secret_http method=POST url=https://api.example.com/v1/keys headers={...}
  store={"name": "example-key", "description": "...", "hosts": ["api.example.com"], "json_pointer": "/key"}
```

- `secret_exec` stores stdout, `secret_http` the body of a 2xx reply. With `json_pointer` only that
  string, else the whole output. You get the number of characters, not the output.
- Let the command print the key on stdout only. If it fails you see its stderr, without the lines
  that repeat stdout, so no `set -x` and no `curl -v`.
- The name must be new; this is checked before anything runs.
- If nothing was stored, the service may still have issued the key: revoke it there, then repeat.

## Use

HTTP (the default, host-pinned):

```
secret_http method=GET url=https://api.wise.com/v1/profiles
  headers={"Authorization": "Bearer {{secret:wise-api-token}}"}
```

Large downloads: add `save_to=/abs/path.json`. Redirects are not followed, and the value is
masked in the reply.

A command (only for secrets requested with `exec=true`):

```
secret_exec env={"WISE_TOKEN": "wise-api-token"} command="python3 fetch.py"
```

The script reads `$WISE_TOKEN`. Output is scrubbed of the value. Send it only to the service it
is for.

## What this protects against

Accidents: a value in the chat, a file, a log or your context. It is no barrier against code that
means harm: a command you run with an `exec` secret has the value and can send it anywhere, and
only known forms of it are masked in the output. So never run code you don't trust with one.

## Where the owner manages them

`vault_request action=where` gives the owner's vault page. It lists every secret (name,
description, who made it, hosts, last use) with rename and delete. The owner can show the values
you generated or stored, never the ones they gave you.
