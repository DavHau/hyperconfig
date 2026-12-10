# omp-resume (./omp_resume.py) with its notice hook beside it, and
# herdr-resume (the boot start of herdr's server, ./default.nix). The
# unit tests (./test_omp_resume.py) run at build.
{
  lib,
  runCommand,
  writeShellScript,
  python3,
}:
let
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./omp_resume.py
      ./omp-resume-notice.ts
      ./test_omp_resume.py
    ];
  };
in
runCommand "omp-resume"
  {
    nativeBuildInputs = [ python3 ];
    meta.mainProgram = "omp-resume";
  }
  ''
    cp ${src}/* .
    python3 -m unittest -v test_omp_resume
    mkdir -p $out/bin $out/share/omp-resume
    cp ${src}/omp_resume.py ${src}/omp-resume-notice.ts $out/share/omp-resume/
    cat > $out/bin/omp-resume <<EOF
    #!${python3}/bin/python3
    import runpy, sys
    sys.path.insert(0, "$out/share/omp-resume")
    runpy.run_path("$out/share/omp-resume/omp_resume.py", run_name="__main__")
    EOF
    chmod +x $out/bin/omp-resume
    # herdr's server for the user's saved session, unless one runs already
    # (Dave's attach can come first, or race this start: then that one serves).
    cp ${writeShellScript "herdr-resume" ''
      running() { herdr status server 2>/dev/null | grep -qx 'status: running'; }
      if running; then
        echo "herdr-resume: herdr's server runs already"
        exit 0
      fi
      cd "$HOME"
      herdr server && exit 0
      rc=$?
      running && exit 0
      exit "$rc"
    ''} $out/bin/herdr-resume
  ''
