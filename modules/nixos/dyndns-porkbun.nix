# Dynamic DNS through the Porkbun API: a timer keeps the A/AAAA records in
# services.porkbun.ipv{4,6}Entries pointed at this machine's address. API
# keys: the shared `porkbun-api` generator (also used by ./porkbun-records).
# services.porkbun.absentEntries are deleted on every run: dropping an entry
# from the lists above only stops updating it, the record stays published.
{config, lib, pkgs, ...}:
let
  cfg = config.services.porkbun;
in
{
  options = {
    services.porkbun.ipv4Entries = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = "List of A records to update";
      example = [ "example.com/A/subdomain" ];
    };
    services.porkbun.ipv6Entries = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = "List of AAAA records to update";
      example = [ "example.com/AAAA/subdomain" ];
    };
    services.porkbun.absentEntries = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = "Records (domain/TYPE/subdomain) to delete on every run, e.g. ones dropped from ipv{4,6}Entries.";
      example = [ "example.com/AAAA/subdomain" ];
    };
  };

  config = {
    clan.core.vars.generators.porkbun-api = {
      share = true;
      prompts.apikey.type = "hidden";
      prompts.apikey.persist = true;
      prompts.secretkey.type = "hidden";
      prompts.secretkey.persist = true;
    };
    systemd.timers.porkbun-dyndns = {
      description = "Update porkbun dynamic dns";
      wantedBy = [ "timers.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      timerConfig.OnCalendar = "*-*-* *:00:00";  # every hour
    };
    systemd.services.porkbun-dyndns = {
      description = "Update porkbun dynamic dns";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      path = [
        pkgs.curl
      ];
      serviceConfig.Type = "oneshot";
      script = lib.optionalString (cfg.ipv4Entries != []) ''
        ipv4=$(curl -4 --silent --fail https://ipv4.icanhazip.com)
        echo "Using IPv4 address: $ipv4"
        for entry in ${toString cfg.ipv4Entries}; do
          echo "Updating entry: $entry"
          curl --silent --show-error "https://api.porkbun.com/api/json/v3/dns/editByNameType/''${entry}" -d "
            {
              \"apikey\": \"$(cat ${config.clan.core.vars.generators.porkbun-api.files.apikey.path})\",
              \"secretapikey\": \"$(cat ${config.clan.core.vars.generators.porkbun-api.files.secretkey.path})\",
              \"content\": \"$ipv4\"
            }
          "
        done
      ''
      + lib.optionalString (cfg.ipv6Entries != []) ''
        ipv6=$(curl -6 --silent --fail https://ipv6.icanhazip.com)
        echo "Using IPv6 address: $ipv6"
        for entry in ${toString cfg.ipv6Entries}; do
          echo "Updating entry: $entry"
          curl --silent --show-error "https://api.porkbun.com/api/json/v3/dns/editByNameType/''${entry}" -d "
            {
              \"apikey\": \"$(cat ${config.clan.core.vars.generators.porkbun-api.files.apikey.path})\",
              \"secretapikey\": \"$(cat ${config.clan.core.vars.generators.porkbun-api.files.secretkey.path})\",
              \"content\": \"$ipv6\"
            }
          "
        done
      ''
      + lib.optionalString (cfg.absentEntries != []) ''
        for entry in ${toString cfg.absentEntries}; do
          echo "Deleting entry (if present): $entry"
          curl --silent --show-error "https://api.porkbun.com/api/json/v3/dns/deleteByNameType/''${entry}" -d "
            {
              \"apikey\": \"$(cat ${config.clan.core.vars.generators.porkbun-api.files.apikey.path})\",
              \"secretapikey\": \"$(cat ${config.clan.core.vars.generators.porkbun-api.files.secretkey.path})\"
            }
          " || true
          echo
        done
      '';
    };
  };
}
