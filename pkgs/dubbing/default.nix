# The AI-dubbing service (docs/ai-dubbing.md): `dubd` (orchestrator on
# som), `dub-worker` (the GPU side on vit) and `dub-stub-stage` (a CPU
# stand-in for the models, the stage API's reference), one Python package
# on the standard library plus guessit (release-name parsing for linking a
# dub to its Stremio video, ./dubbing/resolve.py); hls.js (Apache-2.0, the
# dashboard's player) from its npm tarball. checkPhase runs ./tests (chunk
# planning, the dub track on the film's timeline (tfdt per fragment, one
# init) and the migration of old jobs, playlists,
# untrusted-file arguments, the job store's lease order, the video-id
# resolver with stubbed lookups, listener markers and their API gate, clip
# jobs with a reference track, the jobs-table migration);
# ./tests/browser_check.py and
# timeline_check.py are no unit tests: checks.dubbing runs them.
{
  lib,
  python3,
  ffmpeg-headless,
  fetchurl,
  makeWrapper,
  stdenvNoCC,
}:
let
  hlsJs = fetchurl {
    url = "https://registry.npmjs.org/hls.js/-/hls.js-1.7.5.tgz";
    hash = "sha256-q83cdohRxF1wr7Ptremz5aIwfi2DgCMkRrDVEHPhoU4=";
  };
  python = python3.withPackages (ps: [ ps.guessit ]);
in
stdenvNoCC.mkDerivation {
  pname = "dubbing";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./dubbing
      ./tests
    ];
  };
  nativeBuildInputs = [ makeWrapper ];
  nativeCheckInputs = [
    python
    ffmpeg-headless
  ];
  doCheck = true;
  dontConfigure = true;
  dontBuild = true;
  checkPhase = ''
    runHook preCheck
    python -m unittest discover -s tests -v
    runHook postCheck
  '';
  installPhase = ''
    runHook preInstall
    lib=$out/lib/dubbing
    mkdir -p $lib $out/bin $out/share/dubbing
    cp -r dubbing $lib/
    tar -xzf ${hlsJs} -C $TMPDIR package/dist/hls.min.js
    cp $TMPDIR/package/dist/hls.min.js $out/share/dubbing/hls.min.js
    for p in dubd:dubd dub-worker:worker dub-stub-stage:stub_stage; do
      makeWrapper ${lib.getExe python} $out/bin/''${p%%:*} \
        --add-flags "-m dubbing.''${p#*:}" \
        --set PYTHONPATH $lib \
        --set-default DUB_FFMPEG ${lib.getExe' ffmpeg-headless "ffmpeg"} \
        --set-default DUB_FFPROBE ${lib.getExe' ffmpeg-headless "ffprobe"} \
        --set-default DUB_HLSJS $out/share/dubbing/hls.min.js \
        --set PYTHONDONTWRITEBYTECODE 1
    done
    runHook postInstall
  '';
  # the check needs the package on the path as `dubbing`
  preCheck = ''
    export PYTHONPATH=$PWD
  '';
  doInstallCheck = false;
  passthru = { inherit hlsJs; };
  meta = {
    description = "AI dubbing orchestrator, GPU worker and stub stage";
    license = lib.licenses.mit;
    mainProgram = "dubd";
    platforms = lib.platforms.linux;
  };
}
