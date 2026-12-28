# The part of nixpkgs' gcc-arm-embedded that Pebble apps need: C for the
# Cortex-M3 (thumb/v7-m/nofp, what the SDK compiles for), without the other
# cores' libraries, C++ and gdb: 1.1 GB become about 90 MB.
# ./buildPebbleApp.nix and ../../pebble-workshop compile with the same files,
# so they give the same bytes.
{
  runCommand,
  gcc-arm-embedded,
  removeReferencesTo,
}:
runCommand "pebble-toolchain-${gcc-arm-embedded.version}"
  {
    nativeBuildInputs = [ removeReferencesTo ];
    # Prebuilt, it finds its parts relative to itself; the copies keep the
    # interpreter nixpkgs gave them.
    dontFixup = true;
    disallowedReferences = [ gcc-arm-embedded ];
  }
  ''
    cd ${gcc-arm-embedded}
    core=thumb/v7-m/nofp
    lib=$(echo lib/gcc/arm-none-eabi/*)
    exec=$(echo libexec/gcc/arm-none-eabi/*)
    for f in \
      bin/arm-none-eabi-{ar,as,gcc,ld,ld.bfd,nm,objcopy,objdump,ranlib,readelf,size,strip} \
      arm-none-eabi/bin arm-none-eabi/lib/ldscripts arm-none-eabi/lib/$core \
      $exec/{cc1,collect2,lto-wrapper,liblto_plugin.so} \
      $lib/{include,include-fixed,$core} license.txt
    do
      [ ! -e "$f" ] || { mkdir -p "$out/$(dirname "$f")"; cp -r "$f" "$out/$f"; }
    done
    mkdir -p $out/arm-none-eabi/include
    for f in arm-none-eabi/include/*; do
      [ "$(basename "$f")" = c++ ] || cp -r "$f" $out/arm-none-eabi/include/
    done
    chmod -R u+w $out
    # their rpath names the whole package, which holds no library they load
    find $out -type f -exec remove-references-to -t ${gcc-arm-embedded} {} +

    echo 'int f(int a) { return a / 3; }' > $TMPDIR/t.c
    $out/bin/arm-none-eabi-gcc -mcpu=cortex-m3 -mthumb -Os -c $TMPDIR/t.c -o $TMPDIR/t.o
    [ "$($out/bin/arm-none-eabi-gcc -mcpu=cortex-m3 -mthumb -print-multi-directory)" = "$core" ]
  ''
