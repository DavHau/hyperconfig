# The nginx side of a lan-front site (./default.nix), as a plain function
# so the tests (../bitmagnet/test.nix, ../tribler/test.nix) render the exact
# virtual hosts som serves:
#   - `<name>`: the LAN/agent front on `port`, answering only the Host
#     names in `hostNames` (server_name; nginx matches without the port),
#   - `<name>-other-hosts`: default_server on `port`, 444 (connection
#     closed) for any other Host, DNS-rebinding names and none included,
#   - with `public`: `<name>-public`, the same `locations` at
#     `public.host` (TLS from `public.virtualHost`), every location behind
#     oauth2-proxy (auth_request to `public.authAddress`): no session ->
#     307 to /oauth2/start, i.e. to pocket-id. The session cookie never
#     reaches the backend.
# `locations` are nginx module locations; their extraConfig is kept and
# the gate prepended on the public vhost.
{ lib }:
{
  name,
  port,
  hostNames,
  locations,
  public ? null,
  # Cookie names the backend gets on the public vhost (an app with its
  # own session, e.g. Webtor's `session`): rebuilt from nginx's
  # $cookie_<name>, so the gate's `__Host-lan-front` cookie never reaches
  # the backend. Default: no Cookie header at all.
  passCookies ? [ ],
}:
let
  listen = [
    {
      addr = "0.0.0.0";
      inherit port;
    }
    {
      addr = "[::]";
      inherit port;
    }
  ];
  cookieHeader = lib.concatMapStringsSep "; " (c: "${c}=$cookie_${c}") passCookies;
  gate = ''
    auth_request /.lan-front-auth;
    error_page 401 = @lan-front-login;
    proxy_set_header Cookie "${cookieHeader}";
  '';
  oauth2Headers = ''
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header X-Forwarded-Host $host;
  '';
  gated = lib.mapAttrs (_: l: l // { extraConfig = gate + (l.extraConfig or ""); }) locations;
in
{
  virtualHosts = {
    ${name} = {
      serverName = lib.head hostNames;
      serverAliases = lib.tail hostNames;
      inherit listen locations;
    };
    "${name}-other-hosts" = {
      default = true;
      serverName = "_";
      inherit listen;
      locations."/".return = "444";
    };
  }
  // lib.optionalAttrs (public != null) {
    "${name}-public" = public.virtualHost // {
      serverName = public.host;
      locations = gated // {
        "/oauth2/" = {
          proxyPass = "http://${public.authAddress}";
          recommendedProxySettings = false;
          extraConfig = oauth2Headers;
        };
        "= /.lan-front-auth" = {
          proxyPass = "http://${public.authAddress}/oauth2/auth";
          recommendedProxySettings = false;
          extraConfig = ''
            internal;
            proxy_pass_request_body off;
            proxy_set_header Content-Length "";
          ''
          + oauth2Headers;
        };
        "@lan-front-login".return = "307 https://${public.host}/oauth2/start?rd=https://${public.host}$request_uri";
      };
    };
  };
}
