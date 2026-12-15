# nginx of ./default.nix as a plain function (./test.nix renders exactly
# what som serves):
#   - `virtualHost` (the short host, tv.davhau.com, NO pocket-id: players
#     cannot log in): everything under /<code>/ goes to the add-on's unix
#     socket, except the two streamed kinds nginx serves itself after an
#     auth subrequest to the add-on (it answers the upstream path in
#     X-Nuvio-Upstream, or 403 for an unknown/revoked code or a forged or
#     expired link):
#       /<code>/f/<sealed link>/<name>       -> Webtor's /torrent-http-proxy/
#       /<code>/d/<job>/<video|dub>/<seg>    -> dubd's HLS segments
#     Range requests pass through (nginx forwards Range, the backends
#     answer 206). The location regexes see nginx's decoded $uri, the
#     service checks the raw request line; both agree because encoded
#     dots, slashes and backslashes are refused first, and nginx sends a
#     variable proxy_pass URI as it is (Webtor's percent-encoded file name
#     unchanged). The request line holds a person's code: the vhost logs
#     no request and only critical errors; Referrer-Policy no-referrer.
#     Encoded dots/slashes and dot segments are refused (400). Rate limits
#     per client address (add-on requests and the streamed files apart) and
#     one for the whole host; wrong codes are counted by the add-on itself.
#     WebDAV for TV players (Kodi, VLC, Nova), read-only, the films in the
#     vault: /webdav/... after an auth subrequest to the add-on with the
#     client's Basic credentials (a person's own WebDAV password from the
#     setup page; 401 + challenge otherwise), proxied to Webtor's vault
#     tree (/token/<webdav token>/webdav/vault/..., the token only in the
#     add-on's answer, never at the client). A file's 307 to its signed
#     link is followed here (the player never sees the link, so revoking
#     the person stops the next request), Range passes through; only GET,
#     HEAD, PROPFIND and OPTIONS (others 403); Webtor's errors replaced by
#     plain ones (its HTML pages would echo the token); per-client limit.
#   - `gateway` (127.0.0.1:`gatewayPort`, only root and the add-on's uid may
#     dial it, only nginx answers there: ./default.nix's nftables): the
#     backends' add-on routes with their shared tokens, which only the
#     add-on holds: /webtor/ -> Webtor's add-on, /subs/ -> subtitle-ai,
#     /dub/addon/ -> dubd.
#   - `pageLocations`: /setup/ on Webtor's site, gated by ../lan-front;
#     the signed-in account (oauth2-proxy's X-Auth-Request-Preferred-Username)
#     is passed as X-Nuvio-Account, the client's own header never. The
#     account is the pocket-id username (users cannot rename themselves:
#     ALLOW_OWN_ACCOUNT_EDIT=false, ../../clan/oidc); an admin renaming an
#     account gives that person a new address, and `admins` match by name.
{ lib }:
{
  addonSocket,
  pageSocket,
  webtorBackend,
  subsBackend,
  dubSocket,
  webtorHost,
  subsBase,
}:
let
  codeRe = "[a-hj-km-np-z2-9]{12}";
  uuidRe = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}";
  noTraversal = ''
    if ($request_uri ~* "(%2e|%2f|%5c|%00|/\.\.?(/|$|\?))") {
      return 400;
    }
  '';
  # what a player sends we never forward
  clean = ''
    proxy_set_header Cookie "";
    proxy_set_header Authorization "";
    proxy_set_header X-Nuvio-Account "";
    proxy_set_header X-Original-URI "";
    proxy_set_header X-Real-IP $remote_addr;
  '';
  # backends' headers that could name their tokens or set state
  hide = ''
    proxy_hide_header Set-Cookie;
    proxy_hide_header Link;
    proxy_hide_header Refresh;
    proxy_hide_header Content-Location;
    proxy_hide_header X-Subtitle-AI-Base;
    proxy_hide_header X-Nuvio-Upstream;
  '';
  stream = ''
    proxy_hide_header Location;
    proxy_buffering off;
    proxy_request_buffering off;
    proxy_read_timeout 6h;
    proxy_send_timeout 6h;
    proxy_max_temp_file_size 0;
  '';
  davGate = ''
    auth_request /.nuvio-dav-auth;
    auth_request_set $nuvio_upstream $upstream_http_x_nuvio_upstream;
    limit_except GET PROPFIND OPTIONS { deny all; }
    limit_req zone=nuvio_dav burst=200 nodelay;
  '';
  # Webtor's error pages are HTML naming the request URI (with the token)
  davErrors = ''
    proxy_intercept_errors on;
    # the file's own errors after the 307 too
    recursive_error_pages on;
    error_page 401 = @nuvio-dav-login;
    error_page 403 405 = @nuvio-dav-readonly;
    error_page 400 404 409 413 = @nuvio-dav-missing;
    error_page 500 502 503 504 = @nuvio-dav-down;
  '';
  # web-ui's own answers: every other error status too (the file
  # server's 416 for a bad Range stays its own, in @nuvio-dav-file; 429
  # stays nginx's own rate-limit answer)
  davTreeErrors = ''
    error_page 402 406 407 408 410 411 412 414 415 416 417 418 421 422 423 424 425 426 428 431 451 = @nuvio-dav-missing;
    error_page 501 505 506 507 508 510 511 = @nuvio-dav-down;
  '';
  davError = status: text: extra: {
    return = "${status} \"${text}\\n\"";
    extraConfig = extra + ''
      default_type "text/plain; charset=utf-8";
      add_header Cache-Control "no-store" always;
      add_header Referrer-Policy "no-referrer" always;
      add_header X-Content-Type-Options "nosniff" always;
    '';
  };
  # the WebDAV tree (the films in the vault), at /webdav and /webdav/...
  davLocation = {
    proxyPass = "http://${webtorBackend}$nuvio_upstream$nuvio_dav_rest";
    recommendedProxySettings = false;
    extraConfig = noTraversal + davGate + clean + hide + davErrors + davTreeErrors + ''
      error_page 301 302 303 307 308 = @nuvio-dav-file;
      proxy_hide_header Location;
      proxy_set_header Host ${webtorHost};
      proxy_read_timeout 60s;
      # PROPFIND's XML body (the vhost's 4k is for the add-on)
      client_max_body_size 16k;
    '';
  };
  gate = ''
    auth_request /.nuvio-auth;
    auth_request_set $nuvio_upstream $upstream_http_x_nuvio_upstream;
    error_page 401 403 = @nuvio-denied;
    limit_except GET HEAD { deny all; }
    # no host-wide bucket here: code guessing must not starve playback
    # (these paths need a sealed link the service checks)
    limit_req zone=nuvio_files burst=400 nodelay;
  '';
in
{
  appendHttpConfig = ''
    # per client: an IPv6 client by its /64 (one host holds a whole
    # prefix), IPv4 by its address
    map $remote_addr $nuvio_client {
      "~^(?<nuvio_p64>[0-9a-fA-F]{1,4}:[0-9a-fA-F]{1,4}:[0-9a-fA-F]{1,4}:[0-9a-fA-F]{1,4}):" $nuvio_p64;
      default $remote_addr;
    }
    # plain HTTP: only the bare host and /apk are redirected; a code sent
    # in cleartext is refused, so such an address fails at install
    # instead of working while it leaks
    map "$scheme:$request_uri" $nuvio_cleartext {
      "~^http:/(apk)?$" redirect;
      "~^http:" refuse;
      default "";
    }
    limit_req_zone $nuvio_client zone=nuvio_addon:4m rate=10r/s;
    limit_req_zone $nuvio_client zone=nuvio_files:4m rate=40r/s;
    limit_req_zone $server_name zone=nuvio_host:64k rate=400r/s;
    # WebDAV: listings, the auth answers (guessing) and a player's range
    # requests while seeking
    limit_req_zone $nuvio_client zone=nuvio_dav:4m rate=20r/s;
    # the WebDAV path after /webdav, as sent (still encoded), no query
    map $request_uri $nuvio_dav_rest {
      "~^/webdav(?<nuvio_dav_r>/[^?]*)" $nuvio_dav_r;
      default "/";
    }
    # Webtor's 307 for a WebDAV file: its signed link on Webtor's own
    # file server, absolute on its public name or relative; nothing else
    # (the path is fetched from the loopback backend, never the host named)
    map $nuvio_dav_location $nuvio_dav_file {
      "~^(https?://${lib.escapeRegex webtorHost})?(?<nuvio_dav_f>/torrent-http-proxy/[^#]*)$" $nuvio_dav_f;
      default "";
    }
    # the gateway's path without its /webtor or /subs prefix, as sent
    # (still encoded: a rewrite would pass nginx's decoded form)
    map $request_uri $nuvio_gateway_rest {
      "~^/(webtor|subs)(?<nuvio_gw_r>/[^?]*)" $nuvio_gw_r;
      default "/";
    }
  '';

  # the public vhost's plain-HTTP answers (som serves :80 and :443 in one
  # server, so cleartext requests are not logged either)
  cleartext = ''
    if ($nuvio_cleartext = refuse) {
      return 400;
    }
    if ($nuvio_cleartext = redirect) {
      return 301 https://$host$request_uri;
    }
  '';

  virtualHost = {
    extraConfig = ''
      access_log off;
      error_log stderr crit;
      limit_req_status 429;
      limit_req_log_level info;
      add_header Referrer-Policy "no-referrer" always;
      add_header X-Content-Type-Options "nosniff" always;
      client_max_body_size 4k;
    '';
    locations = {
      "/" = {
        proxyPass = "http://unix:${addonSocket}:";
        recommendedProxySettings = false;
        extraConfig = noTraversal + clean + hide + ''
          limit_except GET HEAD { deny all; }
          limit_req zone=nuvio_addon burst=60 nodelay;
          limit_req zone=nuvio_host burst=2000 nodelay;
          # Webtor's stream list waits for its indexers
          proxy_read_timeout 60s;
        '';
      };
      # a streamed file: Webtor's link, sealed into the path
      "~ \"^/${codeRe}/f/[A-Za-z0-9_-]+/[^/]+$\"" = {
        proxyPass = "http://${webtorBackend}$nuvio_upstream";
        recommendedProxySettings = false;
        extraConfig = noTraversal + gate + clean + hide + stream + ''
          proxy_set_header Host ${webtorHost};
        '';
      };
      # a dub's HLS segment
      "~ \"^/${codeRe}/d/[0-9]+/(video|dub)/[A-Za-z0-9._-]+$\"" = {
        proxyPass = "http://unix:${dubSocket}:$nuvio_upstream";
        recommendedProxySettings = false;
        extraConfig = noTraversal + gate + clean + hide + stream;
      };
      # WebDAV: the films in the vault, per person (Basic), read-only
      # /webdav without the slash is the root too (some players do not
      # follow a 301 on PROPFIND); $nuvio_dav_rest is "/" for it
      "= /webdav" = davLocation;
      "^~ /webdav/" = davLocation;
      # a file: Webtor's signed link, followed here with the player's Range
      "@nuvio-dav-file" = {
        recommendedProxySettings = false;
        extraConfig = ''
          set $nuvio_dav_location $upstream_http_location;
          if ($nuvio_dav_file = "") {
            return 502;
          }
          if ($nuvio_dav_file ~ "(%2e|%2f|%5c|%00|/\.\.?(/|$|\?))") {
            return 502;
          }
          proxy_pass http://${webtorBackend}$nuvio_dav_file;
        '' + clean + hide + stream + davErrors + ''
          proxy_set_header Host ${webtorHost};
        '';
      };
      # wrong or no credentials: the challenge (players ask for the login)
      "@nuvio-dav-login" = davError "401" "login needed" ''
        add_header WWW-Authenticate "Basic realm=\"Dave's films\", charset=\"UTF-8\"" always;
      '';
      "@nuvio-dav-readonly" = davError "403" "read-only" "";
      "@nuvio-dav-missing" = davError "404" "not found" "";
      "@nuvio-dav-down" = davError "502" "not available" "";
      "= /dav-auth" = {
        return = "404 \"not found\\n\"";
        extraConfig = ''
          default_type "text/plain; charset=utf-8";
        '';
      };
      "= /.nuvio-dav-auth" = {
        proxyPass = "http://unix:${addonSocket}:/dav-auth";
        recommendedProxySettings = false;
        extraConfig = ''
          internal;
          proxy_pass_request_body off;
          proxy_set_header Content-Length "";
          proxy_set_header Cookie "";
          proxy_set_header Authorization $http_authorization;
          proxy_set_header X-Original-URI "";
          proxy_set_header X-Real-IP $remote_addr;
        '';
      };
      # the service's own subrequest route, never from outside
      "= /auth" = {
        return = "404 \"not found\\n\"";
        extraConfig = ''
          default_type "text/plain; charset=utf-8";
        '';
      };
      "= /.nuvio-auth" = {
        proxyPass = "http://unix:${addonSocket}:/auth";
        recommendedProxySettings = false;
        extraConfig = ''
          internal;
          proxy_pass_request_body off;
          proxy_set_header Content-Length "";
          proxy_set_header Cookie "";
          proxy_set_header Authorization "";
          proxy_set_header X-Original-URI $request_uri;
          proxy_set_header X-Real-IP $remote_addr;
        '';
      };
      # unknown, revoked or forged: the add-on's own 404
      "@nuvio-denied" = {
        return = "404 \"not found\\n\"";
        extraConfig = ''
          default_type "text/plain; charset=utf-8";
          # a location's add_header replaces the server's: all three here
          add_header Cache-Control "no-store" always;
          add_header Referrer-Policy "no-referrer" always;
          add_header X-Content-Type-Options "nosniff" always;
        '';
      };
    };
  };

  gatewayLocations = {
    "/".return = "404";
    "~ \"^/webtor/token/${uuidRe}/stremio/(catalog|stream|meta|resolve)/\"" = {
      proxyPass = "http://${webtorBackend}$nuvio_gateway_rest";
      recommendedProxySettings = false;
      extraConfig = noTraversal + ''
        proxy_set_header Host ${webtorHost};
        proxy_read_timeout 60s;
      '';
    };
    "~ \"^/subs/token/[0-9a-f]{48}/(subtitles|sub)/\"" = {
      proxyPass = "http://${subsBackend}$nuvio_gateway_rest";
      recommendedProxySettings = false;
      extraConfig = noTraversal + ''
        proxy_set_header X-Subtitle-AI-Base "${subsBase}";
        proxy_read_timeout 30s;
      '';
    };
    "~ \"^/dub/addon/${uuidRe}/(stream|hls)/\"" = {
      proxyPass = "http://unix:${dubSocket}:";
      recommendedProxySettings = false;
      extraConfig = noTraversal + ''
        proxy_read_timeout 30s;
      '';
    };
  };

  pageLocations = {
    "= /setup".return = "301 /setup/";
    "^~ /setup/" = {
      proxyPass = "http://unix:${pageSocket}:";
      recommendedProxySettings = false;
      extraConfig = noTraversal + ''
        auth_request_set $nuvio_account $upstream_http_x_auth_request_preferred_username;
        proxy_set_header Host $host;
        proxy_set_header X-Nuvio-Account $nuvio_account;
        proxy_set_header Authorization "";
        client_max_body_size 4k;
        proxy_hide_header Set-Cookie;
      '';
    };
  };
}
