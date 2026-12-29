# An nginx in front of https servers of two kinds: this host's own vhosts,
# and backends that end TLS themselves. The stream server on `listen` reads
# the SNI without terminating TLS (ssl_preread) and passes the names in
# `routes` through unopened; every other connection goes to this host's own
# vhosts on `httpsSock`.
#
# The own vhosts keep seeing the client's address: the router hands it on in
# a PROXY header, and only the unix socket is trusted to carry one. nginx
# stream's proxy_protocol is one switch per server, so routed traffic takes
# a second hop (`hopSock`) that accepts and drops the header before dialling
# the backend: plain TLS servers work unchanged, and see this host as the
# peer.
#
# { prefix, listen, httpsSock, hopSock, routes } ->
#   prefix     of the two nginx variables, unique per nginx
#   listen     what the router listens on (nginx `listen` parameters)
#   httpsSock, hopSock   unix sockets in nginx's runtime directory
#   routes     [ { host, target } ]: a lowercase name or `*.name`, host:port
# {
#   httpsListen     a services.nginx.defaultListen entry: every https vhost
#                   has to listen there
#   realIpConfig    for services.nginx.appendHttpConfig
#   streamConfig    for services.nginx.streamConfig
# }
{ lib }:
{
  prefix,
  listen,
  httpsSock,
  hopSock,
  routes,
}:
{
  httpsListen = {
    addr = "unix:${httpsSock}";
    ssl = true;
    proxyProtocol = true;
  };
  # Only that socket is a unix one, so only its PROXY header is trusted.
  realIpConfig = ''
    set_real_ip_from unix:;
    real_ip_header proxy_protocol;
  '';
  streamConfig = ''
    map $ssl_preread_server_name ''$${prefix}_hop {
      hostnames;
      default unix:${httpsSock};
    ${lib.concatMapStrings (r: "  ${r.host} unix:${hopSock};\n") routes}
    }
    map $ssl_preread_server_name ''$${prefix}_backend {
      hostnames;
      # unreachable: the first hop sends only slot names here
      default 127.0.0.1:1;
    ${lib.concatMapStrings (r: "  ${r.host} ${r.target};\n") routes}
    }
    server {
    ${lib.concatMapStrings (l: "  listen ${l};\n") listen}  ssl_preread on;
      proxy_protocol on;
      proxy_pass ''$${prefix}_hop;
      proxy_timeout 1h;
    }
    server {
      listen unix:${hopSock} proxy_protocol;
      ssl_preread on;
      proxy_pass ''$${prefix}_backend;
      # a stopped slot or backend fails fast instead of holding the
      # client for nginx's 60s default
      proxy_connect_timeout 5s;
      proxy_timeout 1h;
    }
  '';
}
