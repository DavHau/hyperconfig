# The MDM server of Roman's own, in his Agave's space
# (../../modules/nixos/headwind-mdm/own-server.nix): it manages his phone, and
# his `mdmctl` uses it. This host's server refuses the phone.
{
  imports = [ ../../modules/nixos/headwind-mdm/own-server.nix ];

  hyper.headwindMdm.ownServers.papa-pixel10a = {
    space = "agave-roman";
    user = "t-infra";
    host = "mdm-roman.davhau.com";
    active = true;
  };
  hyper.headwindMdm.removedDevices = [ "papa-pixel10a" ];
}
