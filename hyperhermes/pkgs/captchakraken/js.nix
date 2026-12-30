# The CaptchaKraken browser driver (npm `captchakraken`): finds a captcha
# on a Playwright page, photographs it, and performs the answer. Every
# inference goes through its Python engine (`python -m captchakraken.cli`),
# which here is ./python.nix: the patched engine that never downloads or
# reports anything and talks only to VLLM_BASE_URL.
#
# Upstream's postinstall builds a venv inside the package and pip-installs
# the engine from PyPI, and the driver puts the bundled `python/src` first
# on PYTHONPATH. So the bundled engine is not shipped: `python/` holds only
# links to the Nix engine (`src/captchakraken`, read for models.json) and to
# an interpreter that has it (`.venv/bin/python`, which the driver prefers
# over python3 on PATH).
#
# LGPL-3.0-only since 4.x, as ./python.nix.
{
  lib,
  buildNpmPackage,
  fetchFromGitHub,
  python3,
}:
let
  engine = python3.pkgs.callPackage ./python.nix { };
  python = python3.withPackages (_: [ engine ]);
in
buildNpmPackage (finalAttrs: {
  pname = "captchakraken-js";
  version = "5.5.0";

  src = fetchFromGitHub {
    owner = "CaptchaKraken";
    repo = "CaptchaKraken";
    tag = "v${finalAttrs.version}";
    hash = "sha256-8w9os2ChQZKU74iuPlelAIZLO9ZSi4y/L8ctQz+0iMI=";
  };
  sourceRoot = "${finalAttrs.src.name}/js";
  npmDepsHash = "sha256-reNsmUA8iIDrpbcAi/m8UNtGyjyflivurW8sjZ1iFW8=";

  # postinstall is the venv bootstrap above.
  npmFlags = [ "--ignore-scripts" ];
  # `npm run build` would run prebuild, which copies the engine in.
  dontNpmBuild = true;
  buildPhase = ''
    runHook preBuild
    node_modules/.bin/tsc
    runHook postBuild
  '';

  # Before each ask the driver runs `captchakraken server ensure` when
  # `captchakraken fetch` left ~/.captchakraken/selfhost.json: that command
  # is removed from the engine and nothing here starts a local server.
  postPatch = ''
    substituteInPlace src/solver.ts --replace-fail \
      "if (fs.existsSync(path.join(stateDir, 'selfhost.json'))) await" \
      "if (false) await"
    # `attach` (5.4) drives any browser whose CDP URL it is given: removed
    # here as in the engine (./python.nix), command and library export.
    rm src/attach.ts src/attach-cli.ts
    substituteInPlace src/index.ts \
      --replace-fail "export { solveOverCdp } from './attach';" "" \
      --replace-fail "export type { AttachOptions, AttachResult } from './attach';" ""
    substituteInPlace bin/captchakraken.js --replace-fail \
      "require('../dist/attach-cli').runAttach(process.argv.slice(3)).then((code) => process.exit(code));" \
      "console.error('[captchakraken] attach is not part of this build.'); process.exit(2);"
  '';

  # The driver asks the engine to POST each solve's outcome to the
  # endpoint; the patched engine refuses, so the spawn is skipped as well.
  #
  # reCAPTCHA Enterprise (a sitekey of Google's paid tier, common on shop
  # logins) serves the same widget from /recaptcha/enterprise/ instead of
  # /recaptcha/api2/. Upstream's selector table (captchakraken.config.json)
  # has both paths since 5.x, but its verdict endpoints still name only
  # api2: the enterprise ones are added here.
  postInstall = ''
    pkg=$out/lib/node_modules/captchakraken
    substituteInPlace $pkg/dist/verdicts.js \
      --replace-fail \
        "{ marker: '/recaptcha/api2/reload', read: newBoard }," \
        "{ marker: '/recaptcha/api2/reload', read: newBoard }, { marker: '/recaptcha/enterprise/userverify', read: userVerify }, { marker: '/recaptcha/enterprise/reload', read: newBoard },"
    substituteInPlace $pkg/dist/solver.js --replace-fail \
      "process.env.CAPTCHA_REPORT_OUTCOME === '0'" "true"
    ${lib.getExe python3} - $pkg/package.json <<'EOF'
    import json, sys
    p = json.load(open(sys.argv[1]))
    del p["scripts"]["postinstall"]
    json.dump(p, open(sys.argv[1], "w"), indent=2)
    EOF
    rm -rf $pkg/scripts $pkg/python
    mkdir -p $pkg/python/src $pkg/python/.venv/bin
    ln -s ${engine}/${python3.sitePackages}/captchakraken $pkg/python/src/captchakraken
    ln -s ${lib.getExe python} $pkg/python/.venv/bin/python
  '';

  passthru = { inherit engine python; };

  meta = {
    description = "CaptchaKraken's Playwright captcha driver, on the self-hosted engine";
    homepage = "https://github.com/CaptchaKraken/CaptchaKraken";
    license = lib.licenses.lgpl3Only;
  };
})
