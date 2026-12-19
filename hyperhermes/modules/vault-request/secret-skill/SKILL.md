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

## Where the owner manages them

`vault_request action=where` gives the owner's vault page. It lists every secret (name,
description, hosts, last use) with rename and delete; values are never shown.
