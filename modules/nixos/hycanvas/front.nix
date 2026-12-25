# nginx of ./default.nix: the public virtual host of the design editor.
#
# No login: upstream has accounts only, so a page opened without a session
# cookie, and /login and /signup always, answer ./guest.html, which makes
# this browser its own random guest account and goes on to the page. Shared
# links (/shared/<token>) open without one. Inside the app, "Sign out" and a
# dead session go to the login page without a page load: the script of that
# route is answered with ours (`loginChunks`), which loads /login for real.
#
# Limits per client (IPv4 address, IPv6 /64): requests, saves, exports and
# sign-ins apart; new accounts and connections also for the whole site.
# Bodies: 32 MB where files or designs are sent, else 512 KB; they go to the
# server unbuffered, never into nginx's temp files. What an account may store
# is limited behind this, in ./guard.sql.
#
# Not served (404): the setup wizard; whatever would send mail (none is, the
# server would collect it in memory: sign-in mails, workspace invitations,
# sharing with an address; share links work); second factors (a guest never
# sees its password, so one could only lock it out); the render.* images no
# page of the app uses, whose size a visitor picks.
#
# With `images` the text provider is reported as able to make images: the
# editor asks only that one and ignores the image provider next to it (its
# server does not), so it would refuse to make any. Corrected here because
# the app stays unmodified (../../../pkgs/hycanvas).
{ lib, runCommand, jq, writeText }:
{ backend, frontend, images }:
let
  guestPage = "${./guest.html}";
  redirect = writeText "to-login.js" ''
    location.replace("/login/?next=" + encodeURIComponent(location.pathname + location.search));
  '';
  # nginx locations of the /login and /signup route scripts; their names are
  # hashes of the build.
  loginChunks = runCommand "hycanvas-login-chunks.conf" { nativeBuildInputs = [ jq ]; } ''
    sed -E 's/^self\.__BUILD_MANIFEST = //; s/^\};.*$/}/' \
      ${frontend}/_next/static/*/_buildManifest.js > manifest.json
    jq -r '.["/login"][], .["/signup"][]' manifest.json | sort -u > chunks
    test "$(wc -l < chunks)" -ge 2
    while read -r chunk; do
      test -f "${frontend}/_next/$chunk"
      # the route's own script only, never one another page needs
      test "$(jq -r '.[] | arrays | .[]' manifest.json | grep -cxF "$chunk")" = 1
      cat >> $out <<END
    location = /_next/$chunk {
      alias ${redirect};
      types { }
      default_type "text/javascript; charset=utf-8";
      add_header Cache-Control "no-cache" always;
    }
    END
    done < chunks
  '';
  proxy = ''
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header X-Forwarded-Proto https;
    proxy_set_header X-Forwarded-Host $host;
    # the app believes this one before X-Real-IP
    proxy_set_header True-Client-IP "";
  '';
  to = extraConfig: {
    proxyPass = "http://${backend}";
    recommendedProxySettings = false;
    extraConfig = proxy + extraConfig;
  };
  api = maxBody: ''
    client_max_body_size ${maxBody};
    proxy_read_timeout 300s;
    proxy_request_buffering off;
    proxy_max_temp_file_size 0;
  '';
in
{
  appendHttpConfig = ''
    js_import hycanvas_ratelimit from ${../../../hyperhermes/modules/dashboards/ratelimit.js};
    js_set $hycanvas_client hycanvas_ratelimit.clientNet;
    # an app page without a session cookie
    map "$cookie_hc_refresh:$uri" $hycanvas_guest {
      default 0;
      "~^:/((dashboard|editor|settings|new|present|accept-invite)(/|$)|$)" 1;
    }
    limit_req_zone $hycanvas_client zone=hycanvas_req:10m rate=30r/s;
    limit_req_zone $hycanvas_client zone=hycanvas_heavy:10m rate=10r/m;
    # saves: an empty key (reading) is not counted
    map $request_method $hycanvas_saver {
      default "";
      POST $hycanvas_client;
    }
    limit_req_zone $hycanvas_saver zone=hycanvas_save:10m rate=30r/m;
    limit_req_zone $hycanvas_client zone=hycanvas_login:10m rate=20r/m;
    limit_req_zone $hycanvas_client zone=hycanvas_signup:10m rate=6r/m;
    limit_req_zone $server_name zone=hycanvas_signups:64k rate=60r/m;
    limit_conn_zone $hycanvas_client zone=hycanvas_conn:10m;
    limit_conn_zone $server_name zone=hycanvas_conns:64k;
  '';

  extraConfig = ''
    client_max_body_size 16k;
    limit_req_status 429;
    limit_conn_status 429;
    limit_req zone=hycanvas_req burst=300 nodelay;
    limit_conn hycanvas_conn 100;
    limit_conn hycanvas_conns 2000;
    include ${loginChunks};
  '';

  locations = {
    "/" = to ''
      if ($hycanvas_guest) { rewrite ^ /.guest last; }
    '';
    "~ ^/(login|signup)/?$".extraConfig = "rewrite ^ /.guest last;";
    "= /.guest" = {
      alias = guestPage;
      extraConfig = ''
        internal;
        types { }
        default_type "text/html; charset=utf-8";
        add_header Cache-Control "no-store" always;
        add_header X-Frame-Options "DENY" always;
      '';
    };
    "^~ /installation".return = "404";
    "^~ /bench".return = "404";
    "^~ /api/setup".return = "404";
    "~ ^/api/v1/auth/(password-reset|magic-link|verify-email|mfa|dev)(/|$)".return = "404";

    "^~ /realtime" = to ''
      proxy_set_header Upgrade $http_upgrade;
      proxy_set_header Connection "upgrade";
      proxy_read_timeout 1h;
      proxy_send_timeout 1h;
    '';
    "~ ^/api/v1/designs/[^/]+/render\\.(png|jpg|svg|mp4)$" = {
      priority = 900; # before the exports below
      return = "404";
    };
    "~ ^/api/v1/(workspaces/[^/]+/invitations|designs/[^/]+/grants)/?$" = to ''
      if ($request_method = POST) { return 404; }
    '';

    # The workspace's AI and image provider hold the site's own key (./default.nix
    # `ai`), and upstream's connection test sends the stored key to any
    # address the caller names: read only.
    "~ ^/api/v1/workspaces/[^/]+/ai-((image-)?config|effective)(/|$)" = {
      priority = 900;
    }
    // to (''
      if ($request_method !~ ^(GET|HEAD)$) { return 404; }
    '' + lib.optionalString images ''
      proxy_set_header Accept-Encoding "";
      sub_filter_types application/json;
      sub_filter_once off;
      sub_filter '"capabilities":{"text":true,"image":false,' '"capabilities":{"text":true,"image":true,';
    '');
    # an experimental branch lives in the edit journal only, which is limited
    "~ ^/api/v1/designs/[^/]+/crdt-branches/?$" = to ''
      if ($request_method = POST) { return 404; }
    '';

    "/api/" = to (api "512k");
    # uploads (a grant's chunks come fast), AI requests with pictures
    "~ ^/api/v1/(uploads/|workspaces/[^/]+/assets|ai/|designs/[^/]+/updates/)" = to (api "32m");
    # each stores a whole design
    "~ ^/api/v1/(designs(/bulk-create)?|designs/[^/]+/(snapshots|autofill|versions/.*|edits|brand|brand-version|brand-reviewed|brand-locked-regions)|templates(/[^/]+/apply)?|generate/presentation)/?$" =
      to (api "32m" + ''
        limit_req zone=hycanvas_req burst=300 nodelay;
        limit_req zone=hycanvas_save burst=30 nodelay;
      '');
    "~ ^/api/v1/designs/[^/]+/(render\\.|export/|convert/)" = to (api "32m" + ''
      limit_req zone=hycanvas_heavy burst=20 nodelay;
    '');
    "= /api/v1/auth/login" = to ''
      limit_req zone=hycanvas_login burst=20 nodelay;
    '';
    "= /api/v1/auth/signup" = to ''
      limit_req zone=hycanvas_signup burst=10 nodelay;
      limit_req zone=hycanvas_signups burst=60 nodelay;
    '';
  };
}
