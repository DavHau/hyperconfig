# Ledger Live's app password on amy (view-only: it decrypts the account
# list in ~grmpf/.config/Ledger Live/app.json, it cannot spend), so
# infra can read which accounts exist without Dave pasting it into a chat.
# A persisted prompt, entered via clan-secret-prompt; root-only at
# /run/secrets/per-machine/amy/ledger-live-password/password.
{
  clan.core.vars.generators.ledger-live-password = {
    prompts.password = {
      type = "hidden";
      persist = true;
      description = "Ledger Live app password (view-only lock of the desktop app on amy)";
    };
    files.password = { };
  };
}
