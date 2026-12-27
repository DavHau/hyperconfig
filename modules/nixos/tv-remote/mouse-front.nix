# som's half of ./mouse.nix: TLS for the watch app's phone script. The phone
# app allows no unencrypted connection, and the name is covered by the wildcard
# record and certificate of *.davhau.fyi. The relay checks the token.
{
  config,
  lib,
  inputs,
  ...
}:
let
  exposure = config.services.hyperhermes.exposure;
  # The address, not cm-pi.d: nginx's check refuses names it resolves only at start.
  cm-pi = lib.removeSuffix "\n" (
    inputs.clan-core.clanLib.getPublicValue {
      flake = config.clan.core.settings.directory;
      machine = "cm-pi";
      generator = "yggdrasil";
      file = "address";
    }
  );
in
{
  services.nginx.appendHttpConfig = ''
    js_import tv_mouse_ratelimit from ${../../../hyperhermes/modules/dashboards/ratelimit.js};
    js_set $tv_mouse_client tv_mouse_ratelimit.clientNet;
    limit_req_zone $tv_mouse_client zone=tv_mouse:1m rate=1r/s;
    limit_conn_zone $tv_mouse_client zone=tv_mouse_client:1m;
    limit_conn_zone $server_name zone=tv_mouse_all:1m;
  '';
  services.nginx.virtualHosts.tv-mouse = exposure.virtualHost exposure.certName // {
    serverName = "tv-mouse.${exposure.domain}";
    locations."/".return = "404";
    locations."= /" = {
      proxyPass = "http://[${cm-pi}]:${toString (import ./mouse-port.nix)}";
      proxyWebsockets = true;
      extraConfig = ''
        limit_req zone=tv_mouse burst=10 nodelay;
        limit_conn tv_mouse_client 3;
        limit_conn tv_mouse_all 100;
        proxy_buffering off;
      '';
    };
  };
}
