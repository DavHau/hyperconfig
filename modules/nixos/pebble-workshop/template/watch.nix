# What is on the watch: faces, apps, the active face, settings.
#   pebble-workshop plan     shows what would change
#   pebble-workshop apply    puts it on the watch
#   pebble-workshop undo     back to the state before
#
# Only what stands here is managed; everything else on the watch stays as it
# is. `apps.<name>` are the faces in ./faces and the ready-made ones
# (`ls $(dirname $(readlink -f $(which pebble-workshop)))/../share/pebble-workshop/apps`).
# Body data and notification apps do not belong here: `pebblectl private`.
{ apps }:
{
  apps.example.pbw = "${apps.example}/example.pbw";

  # The face with weather. Its script on the phone needs both permissions.
  # apps.ahead = {
  #   pbw = "${apps.ahead}/ahead.pbw";
  #   network = true;
  #   location = true;
  # };

  face = "example";

  # Settings of the watch; `pebblectl settings` lists names and values.
  # settings = {
  #   clock24h = true;
  #   vibeIntensity = "Low";
  # };
}
