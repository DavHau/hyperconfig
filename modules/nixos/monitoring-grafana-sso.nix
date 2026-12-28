# Grafana of the clan-core monitoring server, published at stats.davhau.com
# behind the clan's pocket-id (modules/clan/oidc, client `grafana`).
# pocket-id only lets the client's allowedGroups sign in; Grafana checks the
# `groups` claim again (allowed_groups) and maps it to a role:
#   `stats`  server admin (Dave): everything.
#   `usage`  org role None: no dashboards, folders, datasources, queries or
#            Explore (probed on Grafana 13.3: 403 / empty lists). Such an
#            account exists only so that its Grafana session opens the
#            TeamClaude usage pages (./monitoring-teamclaude), whose nginx
#            gate accepts any Grafana session. Pages for `stats` only
#            (./owntracks/edi.nix) gate on server admin instead.
# Anyone else is refused (role_attribute_strict). The password login form
# is disabled; the local admin from the grafana-admin vars generator stays
# as an API-only fallback.
{ config, lib, ... }:
let
  domain = "stats.davhau.com";
  issuer = config.hyper.oidc.issuer;
  client = config.hyper.oidc.clients.grafana;
  adminGroup = "stats";
  usageGroup = "usage";
  grafanaPort = config.services.grafana.settings.server.http_port;
in
{
  services.grafana.settings = {
    server = {
      domain = lib.mkForce domain;
      root_url = lib.mkForce "https://${domain}/";
    };
    security = {
      cookie_secure = lib.mkForce true;
      csrf_trusted_origins = lib.mkForce domain;
    };
    auth.disable_login_form = true;
    "auth.generic_oauth" = {
      enabled = true;
      name = "DavHau";
      auto_login = true;
      allow_sign_up = true;
      client_id = client.clientId;
      client_secret = "$__file{/run/credentials/grafana.service/oidc-client-secret}";
      use_pkce = true;
      scopes = "openid profile email groups";
      auth_url = "${issuer}/authorize";
      token_url = "${issuer}/api/oidc/token";
      api_url = "${issuer}/api/oidc/userinfo";
      login_attribute_path = "preferred_username";
      name_attribute_path = "display_name";
      groups_attribute_path = "groups";
      # Not a bare 'GrafanaAdmin': the INI loader unquotes a fully quoted
      # value into a field lookup. Non-members yield false -> strict denies.
      # `None` also takes server admin away (allow_assign_grafana_admin).
      role_attribute_path = "contains(groups[*], '${adminGroup}') && 'GrafanaAdmin' || contains(groups[*], '${usageGroup}') && 'None'";
      allowed_groups = "${adminGroup} ${usageGroup}";
      role_attribute_strict = true;
      allow_assign_grafana_admin = true;
    };
  };

  assertions = [
    {
      assertion = lib.sort lib.lessThan client.allowedGroups == lib.sort lib.lessThan [ adminGroup usageGroup ];
      message = "monitoring-grafana-sso: the grafana client's allowedGroups must be exactly ${adminGroup} and ${usageGroup}, the groups role_attribute_path maps (and every Grafana session also opens /usage/).";
    }
  ];

  systemd.services.grafana.serviceConfig.LoadCredential = [
    "oidc-client-secret:${client.secretFile}"
  ];

  services.nginx.virtualHosts.${domain} = {
    forceSSL = true;
    enableACME = true;
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString grafanaPort}";
      proxyWebsockets = true;
    };
    # the sign-in's code is in the query (./nginx-log-no-query.nix)
    locations."= /login/generic_oauth" = {
      proxyPass = "http://127.0.0.1:${toString grafanaPort}";
      extraConfig = "error_log stderr emerg; add_header Referrer-Policy strict-origin always;";
    };
  };
}
