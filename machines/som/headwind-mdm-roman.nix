# The MDM server of Roman's own, in his Agave's space: stage 1 of the move
# (../../modules/nixos/headwind-mdm/own-server.nix). His phone is still
# managed by this host's server (./headwind-mdm-access-roman.nix).
{
  imports = [ ../../modules/nixos/headwind-mdm/own-server.nix ];

  hyper.headwindMdm.ownServers.papa-pixel10a = {
    space = "agave-roman";
    user = "t-infra";
    host = "mdm-roman.davhau.com";
  };
}
