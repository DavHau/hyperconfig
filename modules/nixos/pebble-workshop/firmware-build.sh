# firmware-build.sh emulator|watch SRC OUT: PebbleOS from a source tree (workshop.py, `firmware build`).
# emulator: images for `firmware try`; watch: the bundle with both slots. Never a recovery image.
# FIRMWARE_DIR holds every cache, so that its quota covers them; BOARD is e.g. obelix_pvt.
set -euo pipefail
what=$1 src=$(readlink -f "$2") out=$3
jobs=${JOBS:-6}
mkdir -p "$out"
if [ -z "${PBL_IN_SHELL:-}" ]; then
  export PBL_IN_SHELL=1 RUSTUP_HOME=$FIRMWARE_DIR/rustup CARGO_HOME=$FIRMWARE_DIR/cargo UV_CACHE_DIR=$FIRMWARE_DIR/uv \
    CCACHE_DIR=$FIRMWARE_DIR/ccache CCACHE_MAXSIZE=1G CMAKE_BUILD_PARALLEL_LEVEL=$jobs TMPDIR=$FIRMWARE_DIR/tmp
  mkdir -p "$TMPDIR" "$GCROOTS"
  cd "$src"
  # The compiler comes from the tree's own flake. A link in a directory called `gcroots` keeps it in the host's
  # store for 90 days (../guest-gcroots).
  exec nice -n 19 nix --extra-experimental-features 'nix-command flakes' develop --max-jobs 1 --cores "$jobs" \
    --profile "$GCROOTS/firmware-devshell" . -c bash "$(readlink -f "$0")" "$what" "$src" "$out"
fi
# clang does not look for libatomic in gcc's directory; Moddable's host tools need it.
export NIX_LDFLAGS="${NIX_LDFLAGS:-} -L$(dirname "$(gcc -print-file-name=libatomic.so)")"
cd "$src"
# The version in the image comes from git: an uncommitted change would carry its parent's name.
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  echo "commit the change first"; exit 1
fi
rm -rf "${out:?}"/*
case $what in
  watch)
    rev=${BOARD#obelix_}
    for slot in 0 1; do
      b=$src/build-$rev-slot$slot
      pbl -b "$b" configure --board "obelix@$rev" -DCONFIG_FIRMWARE_SLOT=$slot -DCONFIG_RELEASE=y
      pbl -b "$b" build
      rm -f "$b"/normal_*.pbz
      pbl -b "$b" bundle
    done
    p0=$(ls "$src/build-$rev-slot0"/normal_*_slot0.pbz)
    p1=$(ls "$src/build-$rev-slot1"/normal_*_slot1.pbz)
    name=$(basename "$p0" _slot0.pbz)
    python3 tools/merge_pbz.py --slot0-pbz "$p0" --slot1-pbz "$p1" --output "$out/$name.pbz"
    # to resolve crash addresses later
    for slot in 0 1; do cp "$src/build-$rev-slot$slot/pebbleos.elf" "$out/$name-slot$slot.elf"; done
    ;;
  emulator)
    b=$src/build-qemu
    pbl -b "$b" configure --board qemu_emery
    pbl -b "$b" build
    pbl -b "$b" build qemu_image_micro qemu_image_spi
    cp "$b"/qemu_micro_flash.bin "$b"/qemu_spi_flash.bin "$out"/
    ;;
esac
ls -la "$out"
