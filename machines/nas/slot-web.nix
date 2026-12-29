# Roman's slot on the internet (docs/roman-nas-slot.md, "Reaching the
# slot"): roman.bruch-bu.de.
#
# casa's LAN is NAT6'd ULA behind router-waldkirch, and the FRITZ!Box in
# front of it lets inbound v6 reach only the router's own WAN address. So
# the name's AAAA is that address (whatever prefix Telekom hands out), and
# the router forwards its tcp 22/80/443 to the slot's ULA
# (../../home-networks/sites.nix `ipv6Forwards`); its A is casa's public v4,
# where the FRITZ!Box forwards 22/80/443 to nas.
#   v6  -> the slot directly: its own sshd, its own web server on 80/443
#          (TLS ends in the slot).
#   v4  -> nas: ssh is DNATed into the slot (container-slots forwardPorts);
#          web goes through nas's nginx below, which holds a cert of its
#          own for the name (DNS-01, so the AAAA leading elsewhere does
#          not matter) and proxies plain http to the slot's port 80. Port
#          80 is passed through as is, so an ACME HTTP-01 client in the
#          slot is answered over both families.
# Both records are kept by porkbun-records every 5 minutes, from what nas
# sees as its public v4 and v6 (the router's NAT6 address): a new prefix
# is in DNS within minutes.
#
# Every <x>.roman.bruch-bu.de is the same machine: `*.roman` CNAMEs to the
# name (A and AAAA follow it), the cert also covers the wildcard, and the
# wildcard vhost proxies to the slot with the Host header kept, so the
# slot's web server can serve several names. daten.roman (his file browser
# on nas) keeps its own record and vhost: an existing name beats the DNS
# wildcard, and nginx picks an exact server_name before a wildcard one. An
# ACME client in the slot can still get a certificate for daten.roman: a
# challenge nas has no token for goes on to the slot's port 80.
#
# Port 443 of nas is an SNI router (hyperhermes/lib/sni-router.nix): the
# names in `passthrough` would go to the slot unopened, none does yet;
# every other connection ends at nas's own vhosts, on a unix socket that
# carries the client's address. Test: ./slot-web-test.nix.
{ config, inputs, lib, pkgs, ... }:
let
  d = import ./container-slots-data.nix;
  name = "roman.bruch-bu.de";
  passthrough = [ ];
  router = inputs.hyperhermes.lib.sniRouter {
    prefix = "slot_web";
    listen = [ "0.0.0.0:443" "[::]:443" ];
    httpsSock = "/run/nginx/https.sock";
    hopSock = "/run/nginx/slot-hop.sock";
    routes = map (host: { inherit host; target = "${d.ipv4}:443"; }) passthrough;
  };
  # The address nas leaves through, published only if it is a global
  # address of that family.
  publicAddress =
    family:
    pkgs.writeShellScript "public-ipv${family}" ''
      a=$(${pkgs.curl}/bin/curl -${family} --silent --fail --max-time 20 https://ipv${family}.icanhazip.com) || exit 1
      ${pkgs.python3}/bin/python3 -c 'import ipaddress, sys; a = ipaddress.ip_address(sys.argv[1]); sys.exit(0 if a.version == ${family} and a.is_global else 1)' "$a" \
        || { echo "not a global v${family} address: $a" >&2; exit 1; }
      echo "$a"
    '';
in
{
  imports = [ ../../modules/nixos/porkbun-records ];

  hyper.porkbunRecords = {
    interval = "*:0/5";
    records.${name} = {
      A.command = [ "${publicAddress "4"}" ];
      AAAA.command = [ "${publicAddress "6"}" ];
    };
    # The zone's `*.bruch-bu.de CNAME nas` stops covering every name below
    # roman.bruch-bu.de once that name has records (RFC 4592: the wildcard
    # only stands in below the closest existing name), so the names under
    # it that used the wildcard need records of their own: his file browser
    # on nas (./file-browser-roman.nix, ./container-slots.nix).
    records."daten.${name}".CNAME = "nas.bruch-bu.de";
    records."*.${name}".CNAME = name;
  };

  security.acme.certs.${name} = {
    extraDomainNames = [ "*.${name}" ];
    dnsProvider = "porkbun";
    credentialFiles = {
      PORKBUN_API_KEY_FILE = config.clan.core.vars.generators.porkbun-api.files.apikey.path;
      PORKBUN_SECRET_API_KEY_FILE = config.clan.core.vars.generators.porkbun-api.files.secretkey.path;
    };
    group = "nginx";
    # a public resolver for lego's checks, not the router's
    dnsResolver = "1.1.1.1:53";
  };
  # The zone's `*.bruch-bu.de CNAME nas` (and `*.roman` itself) would send
  # the challenge elsewhere; both TXTs (name and wildcard) go on
  # _acme-challenge.roman.bruch-bu.de itself.
  systemd.services."acme-order-renew-${name}".environment.LEGO_DISABLE_CNAME_SUPPORT = "true";

  # The router owns 443: a vhost with a listener of its own there would keep
  # nginx, and with it every site, from starting.
  assertions = [
    {
      assertion = lib.all (v: v.listen == [ ] && v.listenAddresses == [ ]) (
        lib.attrValues config.services.nginx.virtualHosts
      );
      message = "machines/nas/slot-web.nix: nginx vhosts on nas take the default listeners (443 belongs to the SNI router).";
    }
  ];
  services.nginx = {
    defaultListen =
      map (addr: { inherit addr; ssl = false; }) config.services.nginx.defaultListenAddresses
      ++ [ router.httpsListen ];
    appendHttpConfig = router.realIpConfig;
    inherit (router) streamConfig;
    # A routed connection takes four of a worker's connections, an own site's
    # three or more; the default is 512 for all sites together.
    eventsConfig = "worker_connections 8192;";
    appendConfig = "worker_rlimit_nofile 32768;";
    # recommendedProxySettings passes Host on as the client sent it
    virtualHosts = {
      "daten.${name}".acmeFallbackHost = "${d.ipv4}:80";
    }
    // lib.genAttrs [ name "*.${name}" ] (_: {
      addSSL = true;
      useACMEHost = name;
      locations."/" = {
        proxyPass = "http://${d.ipv4}:80";
        proxyWebsockets = true;
        recommendedProxySettings = true;
        extraConfig = ''
          client_max_body_size 1G;
          proxy_ignore_headers X-Accel-Redirect;
        '';
      };
    });
  };
}
