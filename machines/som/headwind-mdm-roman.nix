# The MDM server of Roman's own, in his Agave's space: stage 3 of the move
# (../../modules/nixos/headwind-mdm/own-server.nix). His phone reports there and
# his `mdmctl` uses it. This host's server still knows the phone and sends it there.
{
  imports = [ ../../modules/nixos/headwind-mdm/own-server.nix ];

  hyper.headwindMdm.ownServers.papa-pixel10a = {
    space = "agave-roman";
    user = "t-infra";
    host = "mdm-roman.davhau.com";
    active = true;
  };
  hyper.headwindMdm.devices.papa-pixel10a = {
    ownConfiguration = true;
    moveTo = "https://mdm-roman.davhau.com";
  };
}
