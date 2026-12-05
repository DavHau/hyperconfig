# Probes a LAN's DNS server from a machine on that LAN, for the
# lan-dns-down alert in ./monitoring-alerts.nix. Trigger: the home router's
# encrypted forwarder (dnsproxy behind dnsmasq) stayed down for 4 h and
# every LAN client lost DNS while nothing alerted (2026-12-05); the
# router-side self-heal is ../../home-networks/dns-guard.sh.
#
# Every minute a oneshot asks each server for a random name under
# `probeDomain` (random, so dnsmasq's cache can't answer for a dead
# upstream): NOERROR or NXDOMAIN means the whole chain answered, anything
# else (SERVFAIL, REFUSED, a timeout) is a failure. It writes
# lan_dns_probe_success{server} and the run's timestamp to a textfile that
# Alloy pushes, like ./monitoring-zfs-pools.nix.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.monitoringLanDns;
  dir = "/run/lan-dns-probe";
in
{
  options.hyper.monitoringLanDns = {
    servers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "192.168.8.1" ];
      description = "DNS servers on this machine's LAN to probe every minute.";
    };
    probeDomain = lib.mkOption {
      type = lib.types.str;
      default = "lan-dns-probe.davhau.com";
      description = "Random labels under this domain are resolved (any NOERROR/NXDOMAIN answer counts).";
    };
  };

  config = lib.mkIf (cfg.servers != [ ]) {
    users.users.lan-dns-probe = {
      isSystemUser = true;
      group = "lan-dns-probe";
    };
    users.groups.lan-dns-probe = { };

    systemd.services.lan-dns-probe = {
      description = "Probe the LAN's DNS servers for Alloy";
      path = [
        pkgs.dig
        pkgs.coreutils
      ];
      serviceConfig = {
        Type = "oneshot";
        # Not DynamicUser: that puts the RuntimeDirectory under
        # /run/private (0700), where Alloy can't read the textfile.
        User = "lan-dns-probe";
        Group = "lan-dns-probe";
        RuntimeDirectory = "lan-dns-probe";
        RuntimeDirectoryPreserve = true;
        RuntimeDirectoryMode = "0755";
      };
      # Renamed into place so Alloy never reads a half-written file.
      script = ''
        out=${dir}/lan-dns.prom.tmp
        {
          echo "# TYPE lan_dns_probe_success gauge"
          for s in ${lib.escapeShellArgs cfg.servers}; do
            name="$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n').${cfg.probeDomain}"
            status=$(dig +time=5 +tries=2 "@$s" "$name" A | sed -n 's/.*status: \([A-Z]*\),.*/\1/p')
            case "$status" in NOERROR|NXDOMAIN) ok=1 ;; *) ok=0 ;; esac
            echo "lan_dns_probe_success{server=\"$s\"} $ok"
          done
          echo "# TYPE lan_dns_probe_last_run_timestamp_seconds gauge"
          echo "lan_dns_probe_last_run_timestamp_seconds $(date +%s)"
        } > $out
        mv $out ${dir}/lan-dns.prom
      '';
    };

    systemd.timers.lan-dns-probe = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = "1min";
      };
    };

    environment.etc."alloy/lan-dns.alloy".text = ''
      prometheus.exporter.unix "lan_dns" {
        set_collectors = [ "textfile" ]
        textfile {
          directory = "${dir}"
        }
      }

      prometheus.scrape "lan_dns" {
        targets = prometheus.exporter.unix.lan_dns.targets
        forward_to = [prometheus.relabel.lan_dns.receiver]
        scrape_interval = "60s"
      }

      prometheus.relabel "lan_dns" {
        forward_to = [prometheus.remote_write.mimir.receiver]

        rule {
          action = "keep"
          source_labels = ["__name__"]
          regex = "lan_dns_probe_.*"
        }
      }
    '';
  };
}
