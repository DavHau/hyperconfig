# Dave's watch as it should be: faces and apps, active face, settings.
# `nix build .#pebble-watch && pebblectl plan result`, then `apply`; git
# history is the way back. Format: ../../modules/nixos/pebble-link/README.md.
#
# Only what stands here is managed. This repository is public: body data
# (size, weight, age, sex, heart rate zones) and the list of notification
# apps go into `pebblectl private`, which keeps them on som.
{ apps }:
{
  apps.sliding-text.pbw = "${apps.sliding-text}/sliding-text.pbw";
  apps.ahead = {
    pbw = "${apps.ahead}/ahead.pbw";
    network = true; # weather
    location = true;
  };
  face = "ahead";
  settings.lightTouch = "Tap"; # one tap turns the light on
}
