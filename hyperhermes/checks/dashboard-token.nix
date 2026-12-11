# A provisioned dashboard session token for checks whose client drives a
# dashboard's chat socket (/api/ws?token=) as the web chat does
# (./resume/client.py, ./agent-notify/client.py). hermes v1 no longer embeds
# the token in the page it serves ("dashboard" surface: html_token=False,
# hermes_cli/web_server_surface.py); a client authenticates with the
# deployment token instead: HERMES_DASHBOARD_SESSION_TOKEN, here as
# "file:<path>" (hermes_cli/web_server_session_token.py), the file readable
# by the agent's user only. The client gets the same variable.
users:
{ lib, pkgs, ... }:
let
  fileOf = user: "/run/hh-dash-token/${user}";
in
{
  systemd.services = lib.listToAttrs (
    map (
      user:
      lib.nameValuePair "hermes-dashboard-${user}" {
        environment.HERMES_DASHBOARD_SESSION_TOKEN = "file:${fileOf user}";
        after = [ "systemd-tmpfiles-setup.service" ];
      }
    ) users
  );
  systemd.tmpfiles.rules = [ "d /run/hh-dash-token 0755 root root - -" ]
    ++ map (user: "f ${fileOf user} 0400 ${user} root - test-dashboard-token-${user}") users;
}
