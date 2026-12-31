# For the test host (../test.nix): the assertion of ./default.nix on what an Agave without fleetRole is handed, with
# things that are its own and things that are not. `config.test.handedWrong`: the cases it got wrong, to be empty.
{ lib, extendModules, ... }:
let
  name = "agave-roman";
  watch = id: space: {
    inherit id space;
    release.id = "pebble-release" + lib.removePrefix "pebble-link" id;
  };
  instances = {
    dave = watch "pebble-link" null;
    roman = watch "pebble-link-roman" { inherit name; };
    fleet = watch "pebble-link-fleet" { name = "agave-fleet"; };
  };
  adbInstances = {
    dave = {
      id = "phone-adb-dave";
      space = null;
    };
    roman = {
      id = "phone-adb-roman";
      space = { inherit name; };
    };
    fleet = {
      id = "phone-adb-fleet";
      space.name = "agave-fleet";
    };
  };
  phone = space: {
    inherit space;
  };
  devices = {
    his = phone { inherit name; };
    daves = phone null;
    fleets = phone { name = "agave-fleet"; };
  };
  socket = user: path: {
    hyper.spaces.${name}.hostSockets.x = {
      inherit user;
      socket = path;
      guestSocket = "/run/x.sock";
      guestUser = "t-infra";
    };
  };
  flag = f: { containers.${name}.extraFlags = [ f ]; };
  allowed = {
    nothing = { };
    own-watch = socket "pebble-link-roman" "/run/pebble-link-roman/control/control.sock";
    own-release = socket "pebble-link-roman" "/run/pebble-release-roman/release.sock";
    own-phone = socket "headwind-mdm" "/run/headwind-mdm-phone/his.sock";
    own-adb = socket "phone-adb-roman" "/run/phone-adb-roman/adb/adb.sock";
  };
  refused = {
    phone-of-nobody = socket "headwind-mdm" "/run/headwind-mdm-phone/daves.sock";
    phone-of-another-space = socket "headwind-mdm" "/run/headwind-mdm-phone/fleets.sock";
    own-phone-as-another-user = socket "root" "/run/headwind-mdm-phone/his.sock";
    apk-check = socket "headwind-mdm" "/run/headwind-mdm-phone/apk-check.sock";
    mdm-database = socket "headwind-mdm" "/run/headwind-mdm-pg/.s.PGSQL.3343";
    daves-watch = socket "pebble-link" "/run/pebble-link/control/control.sock";
    daves-socket-as-himself = socket "pebble-link-roman" "/run/pebble-link/control/control.sock";
    watch-of-another-space = socket "pebble-link-fleet" "/run/pebble-link-fleet/control/control.sock";
    own-socket-as-another-user = socket "nginx" "/run/pebble-link-roman/control/control.sock";
    daves-adb = socket "phone-adb-dave" "/run/phone-adb-dave/adb/adb.sock";
    daves-adb-as-himself = socket "phone-adb-roman" "/run/phone-adb-dave/adb/adb.sock";
    adb-of-another-space = socket "phone-adb-fleet" "/run/phone-adb-fleet/adb/adb.sock";
    another-service = socket "nginx" "/run/nginx/x.sock";
    directory = flag "--bind=/var/lib/pebble-link:/x";
    directory-read-only = flag "--bind-ro=/var/lib/pebble-link:/x";
    home-of-another-space = flag "--bind=/var/lib/spaces/agave-fleet/home:/x";
    credential = flag "--load-credential=x:/etc/test-vars/pebble-link-tls/key.pem";
    capability = flag "--capability=CAP_SYS_ADMIN";
    bind-mount.containers.${name}.bindMounts."/x".hostPath = "/var/lib/pebble-link";
  };
  passes =
    case:
    let
      inherit
        (extendModules {
          modules = [
            {
              options.hyper.pebbleLink.instances = lib.mkOption { type = lib.types.raw; };
              config.hyper.pebbleLink.instances = instances;
              options.hyper.phoneAdb.instances = lib.mkOption { type = lib.types.raw; };
              config.hyper.phoneAdb.instances = adbInstances;
              options.hyper.headwindMdm.devices = lib.mkOption { type = lib.types.raw; };
              config.hyper.headwindMdm.devices = devices;
            }
            case
          ];
        })
        config
        ;
    in
    # Of the failed ones only: the message of another may not evaluate while it holds.
    !lib.any (
      a: !a.assertion && lib.hasPrefix "spaces/agave: ${name} is handed" a.message
    ) config.assertions;
in
{
  options.test.handedWrong = lib.mkOption { type = lib.types.listOf lib.types.str; };
  config.test.handedWrong =
    map (n: "${n} is refused") (lib.attrNames (lib.filterAttrs (_: c: !passes c) allowed))
    ++ map (n: "${n} is allowed") (lib.attrNames (lib.filterAttrs (_: passes) refused));
}
