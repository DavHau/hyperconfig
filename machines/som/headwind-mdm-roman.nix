# The MDM server of Roman's own, in his Agave's space: stage 2 of the move
# (../../modules/nixos/headwind-mdm/own-server.nix). His phone is sent there;
# his `mdmctl` still uses this host's server (./headwind-mdm-access-roman.nix).
{
  imports = [ ../../modules/nixos/headwind-mdm/own-server.nix ];

  hyper.headwindMdm.ownServers.papa-pixel10a = {
    space = "agave-roman";
    user = "t-infra";
    host = "mdm-roman.davhau.com";
  };
  hyper.headwindMdm.devices.papa-pixel10a.moveTo = "https://mdm-roman.davhau.com";
}
