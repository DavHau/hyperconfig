# Roman's phone, managed by his own Agave (the space agave-roman) on this
# host's MDM (./headwind-mdm.nix): `mdmctl` there, for this phone only.
{
  imports = [ ../../modules/nixos/headwind-mdm/phone-access.nix ];

  hyper.headwindMdm.devices.papa-pixel10a.space = {
    name = "agave-roman";
    user = "t-infra";
  };
}
