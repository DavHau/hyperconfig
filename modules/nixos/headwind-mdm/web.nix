# The nginx rules of Headwind MDM's public vhost (mdm.davhau.com), shared
# by ./default.nix (through ../lan-front) and ./test.nix
# (checks.x86_64-linux.headwind-mdm), so the test exercises what som
# serves. Two sets:
#   - `publicLocations`: what the phone's agent calls, reachable from the
#     whole internet WITHOUT pocket-id (mobile data, any Wi-Fi), each
#     method+path checked against an allowlist taken from the agent's
#     source (hmdm-android v6.42 server/ServerService.java, InstallUtils,
#     PushLongPollingService), rate limited per client address and
#     body-size capped. The server checks X-Request-Signature (SHA-1 of
#     the hash secret + device number or file path: secure.enrollment=1,
#     ./server.nix) on the configuration, notification/polling and file
#     calls, but NOT on POST /rest/public/sync/info (the agent's status
#     report; upstream has no check there): anyone who knows a device
#     number can overwrite that device's reported info (no admin access,
#     no new devices). The devicelog/deviceinfo plugin routes (also
#     unsigned upstream) are not exposed; the agent tolerates their
#     absence. The main app's file Headwind serves unsigned to anyone:
#     nginx checks that one itself (`apkGateInclude`, rendered at runtime
#     from the secret), so our APK, which carries the secret, is not
#     public; every other /files/ request must carry a signature.
#   - `/enroll/`: the enrollment download for a phone's first install (the
#     laptop running adb holds no secret): files of `enrollDir`, which
#     exists only while headwind-mdm-enroll-window.service runs (at most
#     2 h) and holds the signed APK under a fresh random name per window
#     (URL in /run/headwind-mdm-enroll.url, root only); 404 otherwise. Each request is logged
#     to the journal (`journalctl -t headwind_enroll`), without its query
#     (../nginx-log-no-query.nix, from ../../clan/oidc's client role).
#   - `locations`: everything else (the admin web UI, its REST API,
#     uploads), behind ../lan-front's pocket-id gate; Headwind's own login
#     (password from clan vars) comes after that. /rest/internal/ (the
#     server's calls to itself) is 403 from outside either way.
# A raw request path with `%`, `;`, `//` or `/.` never reaches an
# ungated location (nginx matches the normalized path but forwards the
# raw one; Tomcat reads `;` as a path parameter): 403.
_:
{
  backend,
  # nginx include, at runtime: `set $headwind_apk_signature "<SHA1>";`
  apkGateInclude,
  # file name of the signed agent in Headwind's files directory
  apkFile,
  # the non-secret agent.json (hashes of the signed APK)
  agentJson,
  # RuntimeDirectory of the enrollment window (absent when closed)
  enrollDir,
}:
let
  number = "[A-Za-z0-9._-]+";
  proxy = ''
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header X-Forwarded-Proto https;
    proxy_set_header X-Forwarded-Host $host;
  '';
  device = ''
    if ($headwind_raw_refuse) { return 403; }
    limit_req zone=headwind_device burst=40 nodelay;
    limit_conn headwind_conn 16;
    limit_req_status 429;
    limit_conn_status 429;
    proxy_set_header Cookie "";
    proxy_set_header Authorization "";
  ''
  + proxy;
in
{
  appendHttpConfig = ''
    limit_req_zone $binary_remote_addr zone=headwind_device:10m rate=5r/s;
    limit_conn_zone $binary_remote_addr zone=headwind_conn:10m;
    limit_req_zone $binary_remote_addr zone=headwind_static:1m rate=1r/s;
    map $request_uri $headwind_raw_refuse {
      default 0;
      "~^[^?]*(%|;|//|/\.)" 1;
      "~^[^/]" 1;
    }
    map "$request_method:$uri" $headwind_device_ok {
      default 0;
      "~^(GET|POST):/rest/public/sync/configuration/${number}$" 1;
      "~^POST:/rest/public/sync/info$" 1;
      "~^POST:/rest/public/sync/applicationSettings/${number}$" 1;
      "~^GET:/rest/notifications/device/${number}$" 1;
      "~^GET:/rest/notification/polling/${number}$" 1;
    }
  '';

  publicLocations = {
    # The agent's API (any method here is checked by the map above).
    "~ ^/rest/(public/sync/(configuration/${number}|info|applicationSettings/${number})|notifications/device/${number}|notification/polling/${number})$" =
      {
        proxyPass = "http://${backend}";
        recommendedProxySettings = false;
        extraConfig = device + ''
          if ($headwind_device_ok = 0) { return 403; }
          client_max_body_size 2m;
          client_body_buffer_size 2m;
          # long polling: the server holds a request up to 60 s
          proxy_read_timeout 150s;
          proxy_buffering off;
        '';
      };
    # Files the agent installs (apps, icons): GET only; the server checks
    # the signature of each but the main app's.
    "^~ /files/" = {
      proxyPass = "http://${backend}";
      recommendedProxySettings = false;
      extraConfig = device + ''
        limit_except GET { deny all; }
        # Headwind skips its check for any LIKE-suffix of the main app's URL
        if ($http_x_request_signature = "") { return 403; }
        client_max_body_size 1k;
        proxy_read_timeout 300s;
        proxy_max_temp_file_size 0;
      '';
    };
    "= /files/".return = "404";
    # Our agent: only with the signature the agent sends for this path.
    "= /files/${apkFile}" = {
      proxyPass = "http://${backend}";
      recommendedProxySettings = false;
      extraConfig = device + ''
        limit_except GET { deny all; }
        client_max_body_size 1k;
        # fail closed: a default no request can send, overridden by the
        # runtime file if present (a glob: a missing file is no error, so
        # nginx starts even when signing failed)
        set $headwind_apk_signature "unset";
        include ${apkGateInclude};
        if ($http_x_request_signature = "") { return 403; }
        if ($http_x_request_signature != $headwind_apk_signature) { return 403; }
        proxy_max_temp_file_size 0;
      '';
    };
    # Enrollment download, only while the window unit runs (header).
    "^~ /enroll/" = {
      alias = "${enrollDir}/";
      extraConfig = ''
        limit_except GET { deny all; }
        limit_req zone=headwind_static burst=10 nodelay;
        limit_req_status 429;
        if ($headwind_raw_refuse) { return 403; }
        autoindex off;
        access_log syslog:server=unix:/dev/log,tag=headwind_enroll,nohostname combined_no_query;
        types { application/vnd.android.package-archive apk; }
        default_type application/octet-stream;
        add_header Cache-Control "no-store" always;
        add_header X-Content-Type-Options nosniff always;
      '';
    };
    # Hashes of the signed agent (no secret): the enrollment script's check.
    "= /agent.json" = {
      alias = agentJson;
      extraConfig = ''
        limit_except GET { deny all; }
        limit_req zone=headwind_static burst=10 nodelay;
        limit_req_status 429;
        default_type application/json;
        add_header Cache-Control "no-cache" always;
        add_header X-Content-Type-Options nosniff always;
      '';
    };
  };

  locations = {
    "/" = {
      proxyPass = "http://${backend}";
      recommendedProxySettings = false;
      extraConfig = proxy + ''
        proxy_set_header Authorization $http_authorization;
        # APK uploads in the web UI
        client_max_body_size 200m;
        proxy_request_buffering off;
        proxy_read_timeout 300s;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
      '';
    };
    "^~ /rest/internal/".return = "403";
  };
}
