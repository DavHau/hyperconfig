# bitmagnet's HTTP exposure and unit sandbox, shared by ./default.nix and
# ./test.nix (checks.x86_64-linux.bitmagnet), so the test exercises the
# exact rules som serves. The virtual hosts around these locations (LAN
# Host allowlist with 444 for any other Host, the public pocket-id vhost)
# are ../lan-front's.
#
#   - settings: only the HTTP handlers the web UI, agents and Torznab use
#     (upstream's default ["*"] also serves /debug/pprof/*, /metrics and
#     POST /import); CORS limited to the LAN name (upstream: "*").
#   - locations: the disabled handlers refused at the front too, and
#     /graphql only as GET (bitmagnet 0.10 serves the playground page
#     there; gqlgen only sits on POST) or POST with Content-Type
#     application/json: a cross-site page can send multipart/form-data or
#     text/plain without a CORS preflight (gqlgen's MultipartForm transport
#     would execute it), JSON needs one, and that preflight (OPTIONS) is
#     refused with 415, so the CORS origin below is a second layer only
#     (the web UI is same-origin). The same on the LAN port and on the public vhost (where
#     these refusals, rewrite-phase `return`s, answer before the login).
#   - serviceConfig: hardening on top of nixpkgs' sandbox.
#   - webtorUrl (a Webtor base like https://webtor.example, or null): a
#     "Play in Webtor" button next to every magnet link of the web UI,
#     opening <webtorUrl>/ext/magnet?url=<magnet> in a new tab
#     (./webtor-button.js). The UI is prebuilt upstream and embedded in
#     the binary (webui/dist, go:embed), so nginx injects the script into
#     the HTML pages (sub_filter before </head>) and serves it itself.
_:
{
  backend,
  lanOrigin,
  webtorUrl ? null,
}:
let
  inherit (builtins) match readFile replaceStrings toFile;
  # Spliced into a JS string literal: scheme, host and port only.
  safeUrl =
    if match "https?://[A-Za-z0-9.-]+(:[0-9]+)?" webtorUrl != null then
      webtorUrl
    else
      throw "bitmagnet web.nix: webtorUrl must be http(s)://host[:port], got ${webtorUrl}";
  scriptPath = "/webui-webtor-button.js";
  script = toFile "bitmagnet-webtor-button.js" (
    replaceStrings [ "@WEBTOR_URL@" ] [ safeUrl ] (readFile ./webtor-button.js)
  );
  # Only text/html (sub_filter_types' default) is rewritten: the web UI's
  # index.html (also its fallback for every /webui/<route>); JSON, Torznab
  # XML and assets pass untouched. sub_filter needs plain upstream bodies;
  # bitmagnet (gin) does not compress today, so this only guards an upgrade.
  inject = ''
    proxy_set_header Accept-Encoding "";
    sub_filter_once on;
    sub_filter '</head>' '<script src="${scriptPath}" defer></script></head>';
  '';
  withWebtor = webtorUrl != null;
in
{
  settings.http_server = {
    options = [
      "cors"
      "graphql"
      "health"
      "torznab"
      "webui"
    ];
    cors.allowed_origins = [ lanOrigin ];
  };

  serviceConfig = {
    NoNewPrivileges = true;
    CapabilityBoundingSet = "";
    AmbientCapabilities = "";
    SystemCallArchitectures = "native";
    SystemCallFilter = [
      "@system-service"
      "~@privileged"
    ];
    SystemCallErrorNumber = "EPERM";
    ProtectProc = "invisible";
    ProcSubset = "pid";
    UMask = "0077";
  };

  # Method and media type of a /graphql request -> 0 (pass) or the status
  # to refuse it with.
  appendHttpConfig = ''
    map "$request_method:$content_type" $bitmagnet_graphql_refuse {
      default 415;
      "~^(GET|HEAD):" 0;
      "~*^POST:application/json\s*(;.*)?$" 0;
    }
  '';

  locations = {
    "/" = {
      proxyPass = "http://${backend}";
      proxyWebsockets = true;
    }
    // (if withWebtor then { extraConfig = inject; } else { });
    "~* ^/(debug|metrics|import)".return = "404";
    # GET /graphql is bitmagnet's playground page, never gqlgen, so a
    # browser websocket upgrade (always GET) can't reach the Websocket
    # transport (live: upgrades with any Origin get 200, the page, not 101).
    "/graphql" = {
      proxyPass = "http://${backend}";
      proxyWebsockets = true;
      extraConfig = ''
        if ($bitmagnet_graphql_refuse) {
          return 415;
        }
      '';
    };
  }
  // (
    if withWebtor then
      {
        "= ${scriptPath}" = {
          alias = script;
          extraConfig = ''
            add_header Cache-Control "no-cache";
            add_header X-Content-Type-Options nosniff;
          '';
        };
      }
    else
      { }
  );
}
