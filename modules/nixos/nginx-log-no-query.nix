# nginx's access log without query strings, for the whole host: a sign-in
# passes its code, state and request_uri through the query, and nginx's
# default format (`combined`) writes that to /var/log/nginx/access.log, in
# the request and again in the Referer. Same fields as `combined`; whatever
# follows a `?` in those two is left out, the `?` stays.
#
# Set at http level, so it also covers the port 80 redirect servers, which
# take no extraConfig. A vhost or location with an access_log of its own
# keeps that one, and can name the format `combined_no_query` itself
# (./headwind-mdm/web.nix does).
#
# The error log quotes the full request line in a fixed format. On som, where
# a sign-in's code arrives (/oauth2/, /auth/callback, ...) the location says
# `error_log stderr emerg;`: ./lan-front/vhosts.nix, ./spaces/publish.nix,
# ./infra-space/dashboard.nix and hyperhermes' sso, publish, dashboards and
# mail modules; the PDS, whose pages all carry such queries, for its whole
# vhost (./atproto-pds/default.nix). A login service that is down still shows
# as 502 in the access log (not jackett's, which has none). oauth2-proxy's own
# request log, which has the full address too, is off. Everything else keeps
# its error log: the apps' upstream errors (their queries carry no sign-in's
# code) and the refusals of the rate-limited pages that only start a sign-in.
# edi's vhosts keep theirs whole: a backend that fails during a sign-in there
# still gets its callback's query into the journal, and so into Loki.
{
  services.nginx.commonHttpConfig = ''
    map $request $log_request_no_query {
      default $request;
      "" "-";
      "~^(?<log_request_target>[^?]*)\?" "$log_request_target? $server_protocol";
    }
    map $http_referer $log_referer_no_query {
      default $http_referer;
      "" "-";
      "~^(?<log_referer_target>[^?]*)\?" "$log_referer_target?";
    }
    log_format combined_no_query '$remote_addr - $remote_user [$time_local] '
      '"$log_request_no_query" $status $body_bytes_sent '
      '"$log_referer_no_query" "$http_user_agent"';
    access_log /var/log/nginx/access.log combined_no_query;
  '';
}
