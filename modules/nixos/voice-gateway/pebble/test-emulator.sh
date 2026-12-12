#!/usr/bin/env bash
# Emulator check of the watchapp on the Pebble Time 2 platform (emery):
# builds the demo variant (package.nix demo = true: a sample code on
# start), installs it into the SDK's QEMU and saves a screenshot
# (./screenshot-emery.png is the last one). Not a flake check: pebble-tool
# and its qemu-pebble come from the network (PyPI, the Core Devices SDK
# toolchain tarball) and qemu needs a few nixpkgs libraries.
#
#   ./test-emulator.sh <workdir> <toolchain-linux-x86_64.tar.gz>
#
# The toolchain URL comes from https://dash.repebble.com/api/sdk/latest
# (signed, short-lived links); sdk-core is the one package.nix fetches.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(realpath "$1")
toolchain=$(realpath "$2")
mkdir -p "$work"
cd "$work"

nixpkgs='(builtins.getFlake "nixpkgs").legacyPackages.x86_64-linux'
pbw=$(nix build --no-link --print-out-paths --impure --expr \
  "($nixpkgs).callPackage $here/package.nix { demo = true; }")
sdkcore=$(nix eval --raw --impure --expr \
  "(($nixpkgs).callPackage $here/package.nix { }).sdkCore")

mkdir -p x && tar xzf "$sdkcore" -C x && tar xzf "$toolchain" -C x
[ -x ptool/bin/pebble ] || { uv venv -q -p 3.12 ptool && VIRTUAL_ENV=$work/ptool uv pip install -q pebble-tool; }

libs=$(nix build --no-link --print-out-paths nixpkgs#zlib nixpkgs#pixman nixpkgs#libpng \
  nixpkgs#SDL2 nixpkgs#glib.out nixpkgs#alsa-lib nixpkgs#libpulseaudio | sed 's|$|/lib|' | paste -sd:)
ld=$(nix eval --raw nixpkgs#stdenv.cc.bintools.dynamicLinker)
cat > qemu-wrap <<EOF
#!/usr/bin/env bash
export LD_LIBRARY_PATH=$libs
exec $ld $work/x/toolchain-linux-x86_64/bin/qemu-pebble "\$@"
EOF
chmod +x qemu-wrap

export HOME=$work/home PEBBLE_QEMU_PATH=$work/qemu-wrap SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy
sdks=$HOME/.pebble-sdk/SDKs
mkdir -p "$sdks/4.44"
ln -sfn "$work/x/sdk-core" "$sdks/4.44/sdk-core"
ln -sfn "$work/x/toolchain-linux-x86_64" "$sdks/4.44/toolchain"
ln -sfn "$sdks/4.44" "$sdks/current"

trap './ptool/bin/pebble kill >/dev/null 2>&1 || true' EXIT
timeout 200 ./ptool/bin/pebble install --emulator emery "$pbw/voice-unlock.pbw"
for _ in 1 2 3; do sleep 1; done
timeout 60 ./ptool/bin/pebble screenshot --emulator emery --no-open "$work/shot.png"
echo "screenshot: $work/shot.png"
