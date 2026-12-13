# Headwind MDM (../../modules/nixos/headwind-mdm) at https://mdm.davhau.com/:
# the admin UI behind pocket-id + its own login, the phones' agent API
# public. State (database, APKs) backed up. docs/headwind-mdm.md.
{ inputs, pkgs, ... }:
{
  imports = [ ../../modules/nixos/headwind-mdm ];

  hyper.headwindMdm = {
    enable = true;
    publicHost = "mdm.davhau.com";
    stateDataset = "zroot/root/headwind-mdm";
    stateQuota = "10G";
    agent.package = inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.headwind-mdm-agent-apk;
    configurations.agent-mode.apps = [
      "org.fdroid.fdroid"
      "com.aurora.store"
    ];
    apps = import ../../modules/nixos/headwind-mdm/apps.nix;
    devices.papa-pixel10a = {
      configuration = "agent-mode";
      description = "Pixel 10a (GrapheneOS)";
    };
  };
}
