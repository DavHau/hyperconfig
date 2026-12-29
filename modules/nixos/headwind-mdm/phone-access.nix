# `hyper.headwindMdm.devices.<number>.space`: one account of a space (a person's own Agave) manages this one phone, on
# this host's server. The service and its boundary: ./phone-service.nix; here is what the space gets.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.headwindMdm;
  user = "headwind-mdm";
  run = "/run/headwind-mdm-phone";
  phones = lib.filterAttrs (_: d: d.space != null) cfg.devices;
  client = pkgs.writeShellScriptBin "mdmctl" ''
    exec ${pkgs.python3}/bin/python3 -P ${./phone_client.py} "$@"
  '';
in
{
  imports = [ ./phone-service.nix ];

  config = lib.mkIf (cfg.enable && phones != { }) {
    hyper.spaces = lib.mapAttrs' (
      number: d:
      lib.nameValuePair d.space.name {
        hostSockets.headwind-mdm-phone = {
          inherit user;
          socket = "${run}/${number}.sock";
          guestSocket = "/run/headwind-mdm-phone.sock";
          guestUser = d.space.user;
        };
        guestModules = [
          { environment.systemPackages = [ client ]; }
          (import ../spaces/linked-skill.nix {
            unit = "phone-management";
            name = "phone-management";
            source = ./phone-skill;
          })
        ];
      }
    ) phones;
  };
}
