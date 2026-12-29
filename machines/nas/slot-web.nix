# Roman's slot on the internet (docs/roman-nas-slot.md, "Reaching the
# slot"): roman.bruch-bu.de.
#
# casa's LAN is NAT6'd ULA behind router-waldkirch, and the FRITZ!Box in
# front of it lets inbound v6 reach only the router's own WAN address. So
# the name's AAAA is that address (whatever prefix Telekom hands out), and
# the router forwards its tcp 22/80/443 to the slot's ULA
# (../../home-networks/sites.nix `ipv6Forwards`); its A is casa's public v4,
# where the FRITZ!Box forwards 22/80/443 to nas.
#   v6  -> the slot directly: its own sshd, its own web server on 80/443.
#   v4  -> nas: ssh is DNATed into the slot (container-slots forwardPorts);
#          443 is passed on to the slot's 443 unopened, 80 to its 80 as is.
# So TLS ends in the slot over both families: Roman holds every certificate
# of these names himself, by HTTP-01, and nas has none. For v4 his server
# sees nas as the peer (docs/roman-nas-slot.md, "Client addresses").
# Both records are kept by porkbun-records every 5 minutes, from what nas
# sees as its public v4 and v6 (the router's NAT6 address): a new prefix
# is in DNS within minutes.
#
# Every <x>.roman.bruch-bu.de is the same machine: `*.roman` CNAMEs to the
# name (A and AAAA follow it), and the router and the port 80 vhost take the
# wildcard too. A record for one name below it would take that name, and all
# below it, out of the wildcard (RFC 4592).
#
# Port 443 of nas is an SNI router (hyperhermes/lib/sni-router.nix): what is
# not one of these names ends at nas's own vhosts, on a unix socket that
# carries the client's address. Test: ./slot-web-test.nix.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  d = import ./container-slots-data.nix;
  name = "roman.bruch-bu.de";
  names = [
    name
    "*.${name}"
  ];
  router = inputs.hyperhermes.lib.sniRouter {
    prefix = "slot_web";
    listen = [
      "0.0.0.0:443"
      "[::]:443"
    ];
    httpsSock = "/run/nginx/https.sock";
    hopSock = "/run/nginx/slot-hop.sock";
    routes = map (host: {
      inherit host;
      target = "${d.ipv4}:443";
    }) names;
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
    records."*.${name}".CNAME = name;
  };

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
      map (addr: {
        inherit addr;
        ssl = false;
      }) config.services.nginx.defaultListenAddresses
      ++ [ router.httpsListen ];
    appendHttpConfig = router.realIpConfig;
    inherit (router) streamConfig;
    # A routed connection takes four of a worker's connections, an own site's
    # three or more; the default is 512 for all sites together.
    eventsConfig = "worker_connections 8192;";
    appendConfig = "worker_rlimit_nofile 32768;";
    virtualHosts = {
      # A name nas does not know gets nothing. Never the slot: the zone's
      # wildcard points every unused name here, and an ACME client that is
      # reached for them could get their certificates.
      "_" = {
        default = true;
        rejectSSL = true;
        locations."/".return = "404";
      };
      # Port 80 only. recommendedProxySettings passes Host on as sent.
      ${name} = {
        serverAliases = [ "*.${name}" ];
        locations."/" = {
          proxyPass = "http://${d.ipv4}:80";
          proxyWebsockets = true;
          recommendedProxySettings = true;
          extraConfig = ''
            client_max_body_size 1G;
            proxy_ignore_headers X-Accel-Redirect;
          '';
        };
      };
    };
  };
}
