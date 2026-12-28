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
#     reaches the backend. `publicLocations` are added there WITHOUT the
#     gate (endpoints for clients that cannot log in, e.g. a phone's MDM
#     agent; they bring their own checks and limits).
#   - `port = null`: public only, no LAN/agent front (the first two).
# `locations` are nginx module locations; their extraConfig is kept and
# the gate prepended on the public vhost. `httpConfig` (http context, for
# services.nginx.appendHttpConfig) holds the maps `passCookies` needs.
{ lib }:
{
  name,
  port,
  hostNames,
  locations,
  # The LAN port's locations instead of `locations` (null: the same), for
  # an app whose UI must only be reached through the public gate.
  lanLocations ? null,
  public ? null,
  publicLocations ? { },
  # Cookie names the backend gets on the public vhost (an app with its
  # own session, e.g. Webtor's `session`): rebuilt from nginx's
  # $cookie_<name>, so the gate's `__Host-lan-front` cookie never reaches
  # the backend. Only the cookies the browser sent: none -> no Cookie
  # header (nginx drops a header set to ""), never `session=`. Default: no
  # Cookie header at all.
  passCookies ? [ ],
  # Secrets in query strings (an API key, e.g. ../jackett): the site's
  # virtual hosts (LAN, other Host names, public) log no request and only
  # critical errors (server level: the Fetch Metadata gate, the auth
  # subrequest and the login redirect too), and the login's return address
  # drops the query, so it reaches neither nginx's nor oauth2-proxy's log.
  quietLogs ? false,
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
  # nginx variables of this site (cookie names are [A-Za-z0-9_], checked
  # by ./default.nix's option type).
  var = "lan_front_" + lib.replaceStrings [ "-" "." ] [ "_" "_" ] name;
  # Per cookie "; <c>=<value>" if sent, else ""; the header is their
  # concatenation without the leading "; ".
  cookieMaps = lib.concatMapStrings (c: ''
    map $cookie_${c} ''$${var}_cookie_${c} {
      "" "";
      default "; ${c}=$cookie_${c}";
    }
  '') passCookies;
  httpConfig =
    lib.optionalString (passCookies != [ ]) (
      cookieMaps
      + ''
        map "${lib.concatMapStrings (c: "\$${var}_cookie_${c}") passCookies}" ''$${var}_cookies {
          "~^; (?<${var}_rest>.*)$" ''$${var}_rest;
          default "";
        }
      ''
    )
    # the request's path as sent (still encoded), without its query
    + lib.optionalString quietLogs ''
      map $request_uri ''$${var}_path {
        "~^(?<${var}_p>[^?]*)" ''$${var}_p;
        default "/";
      }
    '';
  cookieHeader = lib.optionalString (passCookies != [ ]) "\$${var}_cookies";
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
  quiet = ''
    access_log off;
    error_log stderr crit;
  '';
  gated = lib.mapAttrs (_: l: l // { extraConfig = gate + (l.extraConfig or ""); }) locations;
in
{
  inherit httpConfig;
  virtualHosts =
    lib.optionalAttrs (port != null) {
      ${name} = {
        serverName = lib.head hostNames;
        serverAliases = lib.tail hostNames;
        inherit listen;
        locations = if lanLocations == null then locations else lanLocations;
        extraConfig = lib.optionalString quietLogs quiet;
      };
      "${name}-other-hosts" = {
        default = true;
        serverName = "_";
        inherit listen;
        locations."/".return = "444";
        extraConfig = lib.optionalString quietLogs quiet;
      };
    }
    // lib.optionalAttrs (public != null) {
      "${name}-public" = public.virtualHost // {
        serverName = public.host;
        extraConfig = (public.virtualHost.extraConfig or "") + lib.optionalString quietLogs quiet;
        locations =
          gated
          // publicLocations
          // {
            "/oauth2/" = {
              proxyPass = "http://${public.authAddress}";
              recommendedProxySettings = false;
              # the sign-in's code is in the query (../nginx-log-no-query.nix)
              extraConfig = oauth2Headers + "error_log stderr emerg; add_header_inherit merge; add_header Referrer-Policy strict-origin always;\n";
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
            "@lan-front-login".return =
              "307 https://${public.host}/oauth2/start?rd=https://${public.host}${
                if quietLogs then "\$${var}_path" else "$request_uri"
              }";
          };
      };
    };
}
