# Jackett's nginx locations for ../lan-front (a plain function, so
# ./test.nix renders exactly what som serves). Jackett has no login (no
# admin password), so:
#   - `lanLocations` (LAN/agent port, no login): only the Torznab feeds
#     (/api/v2.0/indexers/<id>/results/torznab[/api]: caps, search; the
#     key checked by Jackett) and the download links (/dl/<id>/, signed
#     with the key); everything else, the UI and the admin API (server
#     config, indexer setup), is 403. An allowlist: ASP.NET routes are
#     case-insensitive, so other spellings just miss it and get 403.
#   - `locations` (public vhost, behind pocket-id): the whole app.
# The key is a query parameter (`apikey`, `jackett_apikey`): the site's
# vhosts log nothing below `crit` (../jackett/default.nix sets lan-front's
# quietLogs). Encoded dots/slashes and dot segments are refused (400): the
# raw request URI goes upstream, so nginx's normalised match must be the
# route Jackett sees. Jackett writes its download links (/dl/...) with the
# Host it was asked under, so that goes on with the port ($host is one
# of the vhost's names: the LAN front answers only listed Host names).
{ lib }:
{ backend }:
let
  # (the vhosts log nothing: lan-front `quietLogs`)
  headers = ''
    proxy_set_header Host $host:$server_port;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    # Jackett builds links with it: never a client's own
    proxy_set_header X-Forwarded-Host $host:$server_port;
  '';
  noTraversal = ''
    if ($request_uri ~* "(%2e|%2f|%5c|/\.\.?(/|$|\?))") {
      return 400;
    }
  '';
  feed = {
    proxyPass = "http://${backend}";
    recommendedProxySettings = false;
    extraConfig = headers + noTraversal + ''
      proxy_read_timeout 60s;
    '';
  };
  # indexer ids, plus the filter feeds' (`tag:x`, `type:public`, `!status:failing`, `,`)
  id = "[A-Za-z0-9!][A-Za-z0-9._:!,-]*";
in
{
  locations = {
    "/" = {
      proxyPass = "http://${backend}";
      recommendedProxySettings = false;
      extraConfig = headers;
    };
  };

  lanLocations = {
    "/".return = "403";
    "~ \"^/api/v2\\.0/indexers/${id}/results/torznab(/api)?/?$\"" = feed;
    "~ \"^/dl/${id}/$\"" = feed;
  };
}
