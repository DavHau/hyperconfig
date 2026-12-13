# Comet's nginx locations for ../lan-front's LAN port (a plain function, so
# ./test.nix renders exactly what som serves). Only the add-on: the
# manifest and the stream lists under Comet's token prefix, with or
# without a config segment:
#   /s/<token>/manifest.json            /s/<token>/<config>/manifest.json
#   /s/<token>/stream/<type>/<id>.json  /s/<token>/<config>/stream/...
# Comet itself checks the token (its add-on routes exist only under the
# prefix, anything else under /s/ is its 404). Everything else is 403:
# the configure page, the admin dashboard, Kodi/ChillLink/Torznab/
# playback/debrid-sync routes, /docs. Encoded dots/slashes and dot
# segments are 400, so the raw URI passed upstream names the matched
# route only. Rate-limited per client address; not in nginx's access log
# (the token is in the path).
{ lib }:
{ backend }:
let
  seg = "[A-Za-z0-9_-]+";
  # Comet's configure page makes the config segment with btoa (standard
  # base64; may contain "/", which this refuses: 403). Unused here: the
  # add-on URL has no config segment (Comet's default config = torrents).
  config = "[A-Za-z0-9+=_-]+";
  noTraversal = ''
    if ($request_uri ~* "(%2e|%2f|%5c|/\.\.?(/|$|\?))") {
      return 400;
    }
  '';
in
{
  appendHttpConfig = ''
    limit_req_zone $binary_remote_addr zone=comet_addon:1m rate=5r/s;
  '';

  locations = {
    "/".return = "403";
    # Requests under the token prefix that match no add-on route: refused
    # too, but kept out of the access log (the token is in the path).
    "/s/" = {
      return = "403";
      extraConfig = "access_log off;";
    };
    "~ \"^/s/${seg}/(${config}/)?(manifest\\.json|stream/(movie|series)/[A-Za-z0-9:._-]+\\.json)$\"" = {
      proxyPass = "http://${backend}";
      extraConfig = noTraversal + ''
        access_log off;
        limit_req zone=comet_addon burst=20 nodelay;
        limit_req_status 429;
        # a live bitmagnet search can take a while
        proxy_read_timeout 120s;
      '';
    };
  };
}
