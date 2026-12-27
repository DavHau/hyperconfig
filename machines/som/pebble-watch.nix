# Dave's watch as it should be: faces and apps, active face, settings.
# `nix build .#pebble-watch && pebblectl plan result`, then `apply`; git
# history is the way back. Format: ../../modules/nixos/pebble-link/README.md.
#
# Only what stands here is managed. This repository is public: body data
# (size, weight, age, sex, heart rate zones) and the list of notification
# apps go into `pebblectl private`, which keeps them on som, and so do the
# rows of the app Home Assistant.
{ apps }:
{
  apps.sliding-text.pbw = "${apps.sliding-text}/sliding-text.pbw";
  apps.ahead = {
    pbw = "${apps.ahead}/ahead.pbw";
    network = true; # weather
    location = true;
  };
  # Address and token come from ./pebble-link.nix, the entities on its first
  # screen from `pebblectl private` (presets.home-assistant.favourites).
  apps.home-assistant = {
    pbw = "${apps.home-assistant}/home-assistant.pbw";
    preset = "home-assistant";
    network = true;
    location = false;
  };
  # Needs our firmware with the gyroscope calls; an older one refuses to start it.
  apps.tv-pointer.pbw = "${apps.tv-pointer}/tv-pointer.pbw";
  face = "ahead";
  settings.lightTouch = "Tap"; # one tap turns the light on
  settings.qlSelect = "tv-pointer"; # hold the middle button on the watchface
}
