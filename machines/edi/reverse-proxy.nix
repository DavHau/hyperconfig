# edi's public reverse proxies.
{ options, ... }:
let
  # Roman's two Home Assistant instances (../../home-assistant/hosts.nix),
  # over the old zerotier "home" net at their 6plane addresses (fixed: the
  # net id and their node ids), so edi always connects from its own 6plane
  # address, the one proxy they trust (hosts.nix `http`). They see the
  # client's address in X-Forwarded-For (overwritten, never appended to:
  # nothing a client sends reaches them), so local_only users are refused
  # from the internet. The location's own proxy_set_header lines replace
  # the global recommendedProxySettings ones, hence the full set here.
  haProxy = backend: {
    forceSSL = true;
    enableACME = true;
    locations."/" = {
      proxyPass = "http://[${backend}]:8123";
      recommendedProxySettings = false;
      proxyWebsockets = true;
      extraConfig = ''
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Forwarded-Proto $scheme;
        # HA trusts edi as a proxy: never pass a client's own
        # X-Forwarded-Host through (it would override host-derived URLs).
        proxy_set_header X-Forwarded-Host $host;
        proxy_pass_header Authorization;
      '';
    };
  };
in
{
  networking.firewall.allowedTCPPorts = [ 80 443 ];
  services.nginx.enable = true;
  # nixpkgs' check of nginx.conf (gixy).
  services.nginx.checkConfig.skips = options.services.nginx.checkConfig.skips.default ++ [
    # the backends' names (*.d) are fixed yggdrasil addresses in /etc/hosts
    "stale_dns_cache"
    # It wants every http-level header repeated in each location that sets
    # one, X-Forwarded-Server included, which no backend here reads. The
    # client-address and host headers are set in every such location.
    "proxy_set_header_redefinition"
  ];
  services.nginx.virtualHosts."bearhouse.davhau.com" = {
    forceSSL = true;
    enableACME = true;
    locations."/" = {
      proxyPass = "http://cm-pi.d:8123";
      proxyWebsockets = true; # needed if you need to use WebSocket
      extraConfig =
        # required when the server wants to use HTTP Authentication
        "proxy_pass_header Authorization;"
        ;
    };
  };
  services.nginx.virtualHosts."nc.davhau.com" = {
    forceSSL = true;
    enableACME = true;
    locations."/" = {
      proxyPass = "http://bam.d:82";
      proxyWebsockets = true; # needed if you need to use WebSocket
      extraConfig =
        # required when the server wants to use HTTP Authentication
        "proxy_pass_header Authorization;"
        ;
    };
  };
  services.nginx.virtualHosts."tasks.davhau.com" = {
    forceSSL = true;
    enableACME = true;
    locations."/" = {
      proxyPass = "http://bam.d:8083";
      proxyWebsockets = true; # needed if you need to use WebSocket
      extraConfig =
        # required when the server wants to use HTTP Authentication
        "proxy_pass_header Authorization;"
        ;
    };
  };
  services.nginx.virtualHosts."playa.bruch-bu.de" = haProxy "fcc0:44a:8642:bb16:41a1::1";
  services.nginx.virtualHosts."casa.bruch-bu.de" = haProxy "fcc0:44a:8669:8c81:6d54::1";
  security.acme = {
    acceptTerms = true;
    defaults.email = "info@davhau.com";
  };
}
