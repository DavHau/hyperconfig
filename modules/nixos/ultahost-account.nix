# The fleet's own login at sgp's provider (UltaHost, a WHMCS client area at
# bill.ultahost.com), so reverse DNS and similar VPS settings no longer need
# the owner's hands. Procedure, scope and the reasons: docs/ultahost.md.
#
# UltaHost's client API (api.ultahost.com) has no reverse-DNS action, and
# its only key scopes are read-only and read/write (orders, payments,
# reinstall, password); so the narrowest credential is a client-area
# sub-user that the account owner invites with service permissions only.
# Its login is a +tag address of the infra agent's mailbox; its password is made
# here, never typed by anyone.
#
# deploy = false: no machine gets the file, sgp included (sgp only names
# the account it belongs to). Infra-space reads it at run time with
# `clan vars get sgp ultahost-account/password` and hands it to the
# browser in memory, as tools/porkbun-dns does with porkbun-api.
{ pkgs, ... }:
{
  clan.core.vars.generators.ultahost-account = {
    files.login = {
      secret = false;
    };
    files.password = {
      secret = true;
      deploy = false;
    };
    runtimeInputs = [ pkgs.openssl ];
    script = ''
      printf '%s' 'infra+ultahost@agents.davhau.com' > "$out/login"
      # 128 random bits, plus one each of the character classes WHMCS's
      # password strength meter asks for.
      printf '%sAa1-' "$(openssl rand -hex 16)" > "$out/password"
    '';
  };
}
