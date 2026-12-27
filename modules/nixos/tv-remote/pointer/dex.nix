# PointerService.java for the TV, as the one file app_process starts. Wired as
# packages.tv-pointer-dex (../../../flake-parts/pebble-link.nix), which has the
# Android SDK of the phone app.
{
  runCommand,
  jdk21_headless,
  androidHome,
}:
runCommand "tv-pointer-dex" { nativeBuildInputs = [ jdk21_headless ]; } ''
  jar=$(echo ${androidHome}/platforms/*/android.jar | cut -d' ' -f1)
  d8=$(echo ${androidHome}/build-tools/*/d8 | cut -d' ' -f1)
  mkdir classes $out
  cp ${./PointerService.java} PointerService.java # javac wants the name without a hash
  javac --release 17 -cp "$jar" -d classes PointerService.java
  bash "$d8" --min-api 34 --lib "$jar" --output $out $(find classes -name '*.class')
''
