# nginx locations of the subtitle-ai add-on for ../lan-front (a plain
# function, so ./test.nix renders exactly what som serves). Only the
# add-on's three routes under its token prefix, each matched by a strict
# regex (token 48 hex, job 32 hex); everything else is 403 (the gated
# public `/` too: there is no UI). Encoded dots/slashes and dot segments
# are refused (400), so the raw URI passed upstream names the matched
# route only. Rate-limited per client address; nginx's access log is off
# there and its error log only takes crit (the token is in the path). nginx tells the add-on the external
# base URL of the vhost (X-Subtitle-AI-Base), which it puts into the
# subtitle URLs it answers; the client's own headers never decide it (on
# the LAN port `$host`, which lan-front's Host allowlist has already
# checked against its names).
{ lib }:
{
  backend,
  publicBase,
  lanBase,
}:
let
  tok = "[0-9a-f]{48}";
  noTraversal = ''
    if ($request_uri ~* "(%2e|%2f|%5c|/\.\.?(/|$|\?))") {
      return 400;
    }
  '';
  route = base: extra: {
    proxyPass = "http://${backend}";
    extraConfig =
      noTraversal
      + ''
        access_log off;
        # the token is in the request line nginx's error log quotes:
        # rate-limit refusals below the log level, upstream errors only
        # at crit
        error_log stderr crit;
        limit_req zone=subtitle_ai burst=40 nodelay;
        limit_req_log_level info;
        limit_req_status 429;
        proxy_set_header X-Subtitle-AI-Base "${base}";
        proxy_hide_header X-Subtitle-AI-Base;
      ''
      + extra;
  };
  routes = base: {
    "~ \"^/token/${tok}/manifest\\.json$\"" = route base "";
    # the add-on waits up to ~2 s for the source search
    "~ \"^/token/${tok}/subtitles/(movie|series)/tt[0-9]{5,10}(:[0-9]{1,4}:[0-9]{1,5})?(/[^/]+)?\\.json$\"" =
      route base ''
        proxy_read_timeout 30s;
      '';
    # a .srt request waits up to ~8 s for the finished file
    "~ \"^/token/${tok}/sub/[0-9a-f]{32}\\.(tha|eng)\\.srt$\"" = route base ''
      proxy_read_timeout 30s;
    '';
    # anything else under the token prefix: refused, not logged
    "/token/" = {
      return = "403";
      extraConfig = "access_log off;";
    };
  };
in
{
  appendHttpConfig = ''
    limit_req_zone $binary_remote_addr zone=subtitle_ai:1m rate=5r/s;
  '';
  # the public vhost's gated locations: nothing (no UI)
  locations."/".return = "403";
  lanLocations = {
    "/".return = "403";
  }
  // routes lanBase;
  publicLocations = routes publicBase;
}
