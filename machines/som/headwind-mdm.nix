# Headwind MDM (../../modules/nixos/headwind-mdm) at https://mdm.davhau.com/:
# the admin UI behind pocket-id + its own login, the phones' agent API
# public. State (database, APKs) backed up. docs/headwind-mdm.md. It signs the
# agent, also for the servers that phones moved to (./headwind-mdm-roman.nix).
{ inputs, pkgs, ... }:
{
  imports = [ ../../modules/nixos/headwind-mdm ];

  hyper.headwindMdm = {
    enable = true;
    publicHost = "mdm.davhau.com";
    stateDataset = "zroot/root/headwind-mdm";
    stateQuota = "10G";
    agent.package = inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.headwind-mdm-agent-apk;
    # for the next phone; none is enrolled here at the moment
    configurations.agent-mode.apps = [
      "org.fdroid.fdroid"
      "com.aurora.store"
    ];
    apps = import ../../modules/nixos/headwind-mdm/apps.nix;
  };
}
