# Web file browsers on nas, one per user, behind nginx's login. Roman's
# runs in his slot, with its login and certificate (./slot-web.nix).
{config, lib, pkgs, ...}:
let
  users = ["manu"];
  portFor = lib.listToAttrs (
    lib.imap0
      (idx: user: {name = user; value = 8500 + idx;})
      users
  );
  userModule = user: {
    security.acme.acceptTerms = true;
    services.nginx.enable = true;
    services.nginx.virtualHosts."daten.${user}.bruch-bu.de" = {
      forceSSL = true;
      enableACME = true;
      # `<user>:<crypt hash>` from the user's password var (./users.nix).
      basicAuthFile =
        config.clan.core.vars.generators."nas-user-password-${user}".files.htpasswd.path;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString portFor.${user}}";
        proxyWebsockets = true;
        extraConfig = ''
          client_max_body_size 4G;
        '';
      };
    };
    systemd.services."filebrowser-${user}" = {
      description = "Filebrowser for user ${user}";
      wantedBy = ["multi-user.target"];
      after = ["network-online.target" "automount.service"];
      wants = ["network-online.target"];
      serviceConfig = {
        User = config.users.users.${user}.name;
        Restart = "always";
      };
      path = [
        pkgs.getent
      ];
      # Start filebrowser without auth (auth done by nginx).
      script = ''
        cd ${config.users.users.${user}.home}
        ${pkgs.filebrowser}/bin/filebrowser --noauth --port ${toString portFor.${user}}
      '';
    };
  };
in
lib.mkMerge (
  map userModule users
)
