# Webtor's nginx locations for ../lan-front (a plain function, so
# ./test.nix renders exactly what som serves):
#   - `locations` (public vhost, behind pocket-id): the whole app, minus
#     the account routes a shared single-account instance must not offer
#     (a password would put a second login in front of everyone; delete;
#     the export lists every token; the add-on token is declarative, so
#     its generate/regenerate buttons are refused too); a plain visit of
#     the home page (`/`, `/de/`) is redirected to Discover.
#   - `lanLocations` (LAN/agent port, no login): Webtor's auth middleware
#     makes every request the one account (no admin password), so the UI
#     is not served here; only the API (/api/, Bearer key checked by
#     Webtor; dot segments refused as below), plus the ungated locations.
#   - `publicLocations` (public vhost, NO gate; the same are in
#     `lanLocations`): the Stremio add-on under
#     /token/<uuid>/stremio/ (catalog, stream, meta, resolve check the
#     token and its scope stremio:read in Webtor; manifest.json is static
#     and answers any well-formed uuid) and
#     /torrent-http-proxy/ (file links signed by Webtor, 403 without),
#     each rate-limited per client address (the manifest names its
#     catalogs itself: ./web-ui-vault-catalog.patch). Encoded dots/slashes and
#     dot segments are refused there (400), so a raw URI passed upstream
#     can never name another route than the one nginx matched.
{ lib }:
{ backend }:
let
  uuidRe = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}";
  stream = ''
    proxy_buffering off;
    proxy_request_buffering off;
    proxy_read_timeout 6h;
    proxy_send_timeout 6h;
    proxy_max_temp_file_size 0;
  '';
  noTraversal = ''
    if ($request_uri ~* "(%2e|%2f|%5c|/\.\.?(/|$|\?))") {
      return 400;
    }
  '';
  addonLimit = ''
    limit_req zone=webtor_addon burst=40 nodelay;
    limit_req_status 429;
  '';
  ungated = {
    "~ \"^/token/${uuidRe}/stremio/manifest\\.json$\"" = {
      proxyPass = "http://${backend}";
      extraConfig = noTraversal + addonLimit;
    };
    "~ \"^/token/${uuidRe}/stremio/(catalog|stream|meta|resolve)/\"" = {
      proxyPass = "http://${backend}";
      extraConfig = noTraversal + stream + addonLimit;
    };
    "/torrent-http-proxy/" = {
      proxyPass = "http://${backend}";
      extraConfig = noTraversal + stream + ''
        limit_req zone=webtor_files burst=200 nodelay;
        limit_req_status 429;
      '';
    };
  };
  app = {
    proxyPass = "http://${backend}";
    proxyWebsockets = true;
    extraConfig = stream + ''
      client_max_body_size 64m;
    '';
  };
  # A plain visit of the home page (GET/HEAD, no query) goes to Discover;
  # the rest of `/` stays the app: the magnet/upload forms POST to `/`,
  # failed ones come back as `/?status=error&err=...`, and the old front
  # page (Continue Watching, the big magnet field) is `/?home`
  # (./web-ui-landing.patch links it from Discover). `return` runs before
  # the gate's auth_request, so a visitor without a session goes to the
  # login with Discover as the way back. Relative Location (no host/port
  # rewriting), no query in it.
  landing = target: app // {
    extraConfig = ''
      absolute_redirect off;
      if ($webtor_landing) {
        return 302 ${target};
      }
    ''
    + app.extraConfig;
  };
in
{
  appendHttpConfig = ''
    limit_req_zone $binary_remote_addr zone=webtor_addon:1m rate=5r/s;
    limit_req_zone $binary_remote_addr zone=webtor_files:1m rate=20r/s;
    map "$request_method:$args" $webtor_landing {
      default 0;
      "GET:" 1;
      "HEAD:" 1;
    }
  '';

  locations = {
    "/" = app;
    # Discover is the landing page (Dave: "that's what people actually
    # want"): an nginx redirect of exactly the home page rather than a
    # template change, so it survives upstream template/route changes and
    # the home page's own handler (POST /, error returns) stays untouched.
    "= /" = landing "/discover";
    # the language roots (/de/, /de): upstream's i18n middleware takes any
    # two-letter first segment of a known locale as the language (/en/ is
    # its own 301 to the unprefixed path); a two-letter segment names no
    # other route, so the pattern needs no locale list to follow upstream
    "~ \"^/(?<webtor_lang>[a-z]{2})/?$\"" = landing "/$webtor_lang/discover";
    # Anywhere in the path, any case: Webtor strips a language prefix
    # (/ru/profile/export is /profile/export to it) and serves its routes
    # under /token/<token>/ too (and /ru/token/<token>/...).
    # `[\s\S]`, not `.`: that stops at a newline (%0A).
    "~* ^[\\s\\S]*/(profile/(password|delete|email|export)|stremio/url/)".return = "403";
  };

  lanLocations = {
    "/".return = "403";
    "/api/" = app // {
      extraConfig = noTraversal + app.extraConfig;
    };
  }
  // ungated;

  publicLocations = ungated;
}
