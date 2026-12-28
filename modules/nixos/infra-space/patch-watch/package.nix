# patch-watch (./patch_watch.py), its replay tests run at build. The command
# takes its config from $PATCH_WATCH_CONFIG (../patch-watch.nix sets it);
# `export` and `collect` need none.
{
  pkgs,
  config ? null,
}:
pkgs.runCommand "patch-watch"
  {
    nativeBuildInputs = [
      pkgs.python3
      pkgs.makeWrapper
    ];
    meta.mainProgram = "patch-watch";
  }
  ''
    cp ${./patch_watch.py} patch_watch.py
    cp ${./test_patch_watch.py} test_patch_watch.py
    cp ${./replay.json} replay.json
    python3 -m unittest -v test_patch_watch
    makeWrapper ${pkgs.python3}/bin/python3 $out/bin/patch-watch \
      --add-flags "-P ${./patch_watch.py}" \
      ${pkgs.lib.optionalString (config != null) "--set-default PATCH_WATCH_CONFIG ${config}"} \
      --prefix PATH : ${
        pkgs.lib.makeBinPath [
          pkgs.coreutils
          pkgs.openssh
        ]
      }
  ''
