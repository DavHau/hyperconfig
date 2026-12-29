/*
  Owner gate for the guest's pages behind the host's nginx
  (`infraSpace.rootOnlyPorts`): inside the guest only root may dial these
  ports, as with hermes' own. The host's nginx comes in through the veth,
  not on this path. Used by ./secret-prompt and ./prompt-page.

  Its own chain, rebuilt whenever the firewall flushes the tables, as
  hyperhermes' hermes-firewall does.
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  ports = config.infraSpace.rootOnlyPorts;
  chain = "root-only-ports";
  match = "-o lo -p tcp -m conntrack --ctstate NEW -j ${chain}";
in
{
  options.infraSpace.rootOnlyPorts = lib.mkOption {
    type = lib.types.listOf lib.types.port;
    default = [ ];
    description = "TCP ports of the guest that, inside the guest, only root may dial.";
  };

  config = lib.mkIf (ports != [ ]) {
    systemd.services.root-only-ports = {
      description = "Owner gate on the pages' ports inside the guest";
      wantedBy = [ "multi-user.target" ];
      after = [
        "firewall.service"
        "nftables.service"
      ];
      partOf =
        lib.optional config.networking.nftables.enable "nftables.service"
        ++ lib.optional (!config.networking.nftables.enable) "firewall.service";
      path = [ pkgs.iptables ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        iptables -w -N ${chain} 2>/dev/null || true
        iptables -w -F ${chain}
        iptables -w -A ${chain} -m owner --uid-owner 0 -j RETURN
        ${lib.concatMapStringsSep "\n" (
          port: "iptables -w -A ${chain} -p tcp --dport ${toString port} -j REJECT --reject-with tcp-reset"
        ) ports}
        iptables -w -C OUTPUT ${match} 2>/dev/null || iptables -w -I OUTPUT 1 ${match}
      '';
      preStop = ''
        iptables -w -D OUTPUT ${match} 2>/dev/null || true
        iptables -w -F ${chain} 2>/dev/null || true
        iptables -w -X ${chain} 2>/dev/null || true
      '';
    };
  };
}
