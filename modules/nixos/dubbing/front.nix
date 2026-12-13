# nginx locations of the dubbing dashboard and add-on for ../lan-front,
# mounted into Webtor's site (webtor.davhau.com/dub/; a plain function so
# ./test.nix renders what som serves):
#   - `locations` (gated by pocket-id): /dub/ (dashboard, JSON API, HLS) to
#     dubd's unix socket. State changes also need dubd's X-Dub-Request
#     header, which a cross-site form cannot send; the Fetch Metadata gate
#     (hyperhermes exposure) refuses cross-site requests on top.
#   - `publicLocations` (NO gate): /dub/addon/<uuid>/ for the Stremio/Nuvio
#     add-on and the HLS it links (players cannot log in); dubd checks the
#     token, nginx rate-limits and refuses encoded or dot-segment paths.
{ lib }:
{ socket }:
let
  uuidRe = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}";
  noTraversal = ''
    if ($request_uri ~* "(%2e|%2f|%5c|/\.\.?(/|$|\?))") {
      return 400;
    }
  '';
  common = ''
    proxy_buffering off;
    proxy_read_timeout 300s;
    client_max_body_size 64k;
  '';
in
{
  appendHttpConfig = ''
    limit_req_zone $binary_remote_addr zone=dub_addon:1m rate=20r/s;
  '';
  locations."/dub/" = {
    proxyPass = "http://unix:${socket}:";
    extraConfig = noTraversal + common;
  };
  publicLocations."~ \"^/dub/addon/${uuidRe}/\"" = {
    proxyPass = "http://unix:${socket}:";
    extraConfig =
      noTraversal
      + common
      + ''
        limit_except GET HEAD { deny all; }
        limit_req zone=dub_addon burst=200 nodelay;
        limit_req_status 429;
      '';
  };
}
