# som's share of the fleet-admin container and the agent spaces:
# infra-space with its always-on hermes and its dashboard, and the
# spaces Dave reaches from his desktops.
{ config, lib, ... }:
{
  # the agent's own state, daily to nas
  imports = [ ../../modules/nixos/infra-space/backup.nix ];

  hyper.infraSpace.enable = true;

  # The always-on infra agent runs here only; amy's member is the backup.
  hyper.infraSpace.hermes = true;
  # Its deploys build here, on som, and upload the closures to the
  # targets (som offloads nothing: no nix.buildMachines).
  hyper.infraSpace.buildOnHost = true;
  # set by ./memory-priorities.nix
  hyper.infraSpace.memoryLimitGiB = 34;
  # the emulated phone of the companion-app tests needs hardware
  # virtualisation
  hyper.infraSpace.kvm = true;

  # geninf-space's keys are the gi-infra and agave spaces' (renamed, not
  # regenerated); agave-fleet is Dave's Agave at https://agave.davhau.com;
  # modules/nixos/spaces/README.md has which public keys go where.
  hyper.spaces = lib.mkMerge [
    (lib.genAttrs [ "geninf-space" "agave-fleet" "agave-roman" ] (_: { enable = true; }))
    {
      # his agents build for his watch (modules/nixos/spaces/pebble-workshop.nix)
      agave-roman.pebbleWorkshop = {
        enable = true;
        dataset = "zroot/root/nobackup/pebble-firmware";
        # 4 of the 16 cores, with their second threads
        cpus = "12-15,28-31";
      };
    }
  ];
  # The infra-space agent's dashboard at https://infra-space.davhau.fyi/,
  # Dave only: its pocket-id client from the inventory
  # (../../modules/nixos/infra-space/dashboard-account.nix), TLS and the
  # cross-origin gate from the agents' exposure, like their dashboards.
  hyper.infraSpace.dashboard =
    let
      account = import ../../modules/nixos/infra-space/dashboard-account.nix;
      exposure = config.services.hyperhermes.exposure;
      dashboard = config.hyper.infraSpace.dashboard;
    in
    {
      enable = true;
      host = "${account.name}.${exposure.domain}";
      url = exposure.urlOf dashboard.host;
      inherit (config.hyper.oidc) issuer;
      inherit (config.services.hyperhermes.sso) authorizationEndpoint;
      clientSecretFile = toString config.hyper.oidc.clients.${dashboard.clientId}.secretFile;
      virtualHost = exposure.virtualHost exposure.certName;
    };
  # The secret reaches the guest as a credential, read at container start
  # (../../modules/nixos/infra-space/default.nix).
  clan.core.vars.generators."oidc-client-${config.hyper.infraSpace.dashboard.clientId}".files.secret.restartUnits =
    [ "container@infra-space.service" ];
  services.hyperhermes.exposure.fetchMetadataGate.virtualHosts = [ "infra-space-dashboard" ];
  # Explicit, as the dashboards module gives its names: the wildcard would
  # stop answering once a name below it exists.
  services.hyperhermes.exposure.records.${config.hyper.infraSpace.dashboard.host} =
    config.services.hyperhermes.exposure.hostRecords;
}
