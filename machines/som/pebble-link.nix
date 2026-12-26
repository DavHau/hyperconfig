# Dave's Pebble Time 2, controlled by the infra agent through his phone
# (../../modules/nixos/pebble-link).
{
  imports = [ ../../modules/nixos/pebble-link ];
  hyper.pebbleLink = {
    enable = true;
    host = "watch.davhau.com";
  };
}
