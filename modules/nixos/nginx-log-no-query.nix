# nginx's access log without query strings, for the whole host: a sign-in
# passes its code, state and request_uri through the query, and nginx's
# default format (`combined`) writes that to /var/log/nginx/access.log, in
# the request and again in the Referer. Same fields as `combined`; whatever
# follows a `?` in those two is left out, the `?` stays.
#
# Set at http level, so it also covers the port 80 redirect servers, which
# take no extraConfig. A vhost or location with an access_log of its own
# keeps that one. The error log quotes the full request line in a fixed
# format: a vhost whose queries are secret sets its own level
# (./atproto-pds/default.nix does).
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
