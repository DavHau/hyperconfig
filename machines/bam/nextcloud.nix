# Nextcloud behind nc.davhau.com (edi's reverse proxy). Login also via the
# clan's pocket-id (modules/clan/oidc, client `nextcloud`): user_oidc with
# unique-uid off and the uid mapped from preferred_username, so an OIDC
# login lands on the existing local account of the same name (soft
# auto-provisioning, upstream default). Password login stays enabled.
#
# nc.davhau.com terminates TLS on edi and proxies plain http to bam.d:82;
# user_oidc refuses to start a login on what looks like http, so requests
# arriving from edi (its yggdrasil address, a public clan var) are treated
# as https. Direct http://bam.d:82 use is unaffected.
# Test: ./nextcloud-test.nix.
{config, lib, pkgs, inputs, ...}:
let
  oidc = config.hyper.oidc.clients.nextcloud;
  occ = lib.getExe config.services.nextcloud.occ;
  ediYgg = inputs.clan-core.clanLib.getPublicValue {
    flake = config.clan.core.settings.directory;
    machine = "edi";
    generator = "yggdrasil";
    file = "address";
  };
in {
  services.nextcloud = {
    enable = true;
    # Nextcloud upgrades one major version at a time: bump this by one
    # and deploy before the next.
    package = pkgs.nextcloud33;
    hostName = "nextcloud";
    config.dbtype = "pgsql";
    database.createLocally = true;
    extraAppsEnable = true;
    extraApps = {
      inherit (config.services.nextcloud.package.packages.apps)
        deck
        tasks
        user_oidc
        ;
    };
    settings = {
      trusted_domains = [ "bam.d" "nc.davhau.com" ];
      trusted_proxies = [ ediYgg ];
      overwritecondaddr = "^${lib.escapeRegex ediYgg}$";
      overwriteprotocol = "https";
      overwritehost = "nc.davhau.com";
    };
  };

  # the database: ../../modules/nixos/postgres-dumps
  clan.core.state.nextcloud.folders = [ "/var/lib/nextcloud/config" "/var/lib/nextcloud/data" ];

  services.nginx.virtualHosts.${config.services.nextcloud.hostName} = {
    listen = [
      {
        addr = "0.0.0.0";
        port = 82;
      }
      {
        addr = "[::]";
        port = 82;
      }
    ];
    # the name edi asks for; modules/clan/oidc's check of the sign-in's
    # callback finds this vhost by it
    serverAliases = [ "nc.davhau.com" ];
    # The sign-in's code is in the query
    # (../../modules/nixos/nginx-log-no-query.nix). Straight to PHP, with the
    # parameters Nextcloud reads, as nixpkgs' `.php` location sets them: a
    # redirect into that location would log its errors there.
    # Nextcloud writes REQUEST_URI into each entry of its own log and has no
    # setting against it, so it gets the address without the query here; the
    # parameters come from QUERY_STRING. The traces of logged exceptions have no
    # arguments, as nixpkgs' php.ini sets zend.exception_ignore_args. (At
    # loglevel 0, debug, user_oidc logs the code itself.)
    locations."= /apps/user_oidc/code".extraConfig = ''
      error_log stderr emerg;
      add_header_inherit merge;
      add_header Referrer-Policy strict-origin always;
      include ${config.services.nginx.package}/conf/fastcgi.conf;
      fastcgi_param SCRIPT_NAME /index.php;
      fastcgi_param SCRIPT_FILENAME $document_root/index.php;
      fastcgi_param PATH_INFO /apps/user_oidc/code;
      fastcgi_param REQUEST_URI /apps/user_oidc/code;
      fastcgi_param HTTPS ${if config.services.nextcloud.https then "on" else "off"};
      fastcgi_param modHeadersAvailable true;
      fastcgi_param front_controller_active true;
      fastcgi_pass unix:${config.services.phpfpm.pools.nextcloud.socket};
      fastcgi_intercept_errors on;
      fastcgi_read_timeout ${toString config.services.nextcloud.fastcgiTimeout}s;
    '';
  };

  # The provider lives in the database; `user_oidc:provider` is an upsert,
  # so re-running it on every activation keeps it declarative. The secret
  # is root-owned and rides in through LoadCredential (%d = its directory).
  systemd.services.nextcloud-oidc-provider = {
    description = "Register the clan's pocket-id as Nextcloud login provider";
    after = [ "nextcloud-setup.service" ];
    requires = [ "nextcloud-setup.service" ];
    wantedBy = [ "multi-user.target" ];
    restartTriggers = [ config.hyper.oidc.issuer oidc.secretFile ];
    serviceConfig = {
      Type = "oneshot";
      User = "nextcloud";
      LoadCredential = [ "oidc_client_secret:${oidc.secretFile}" ];
      ExecCondition = "${occ} status --exit-code";
      ExecStart = lib.escapeShellArgs [
        occ "user_oidc:provider" "davhau"
        "--clientid=${oidc.clientId}"
        "--clientsecret-file=%d/oidc_client_secret"
        "--discoveryuri=${config.hyper.oidc.issuer}/.well-known/openid-configuration"
        "--scope=openid email profile"
        "--unique-uid=0"
        "--mapping-uid=preferred_username"
        "--mapping-email=email"
        "--mapping-display-name=name"
      ];
    };
  };

  # The nextcloud admin's password, a record only: no service reads it
  # (services.nextcloud.config.adminpassFile is gone upstream).
  clan.core.vars.generators.nextcloud-admin = {
    files.password.secret = true;
    runtimeInputs = [
      pkgs.xkcdpass
    ];

    script =''
      xkcdpass --numwords 4 --delimiter - --count 1 | tr -d "\n" > "$out"/password
    '';
  };

  networking.firewall.interfaces.ygg.allowedTCPPorts = [ 80 82 ];
}
