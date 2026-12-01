# Offline check of ../../pkgs/hermes-zulip-plugin in hermes' own
# interpreter (the patched package's venv): upstream's tests, adapted by
# ./upstream-tests.patch where hyperhermes changes behaviour (the trigger is
# the `mentioned` flag, senders must be allowlisted, a DM is chat type dm,
# a long reply is one message, no private-stream policy for their unknown
# streams; the plugin loads as a package, as hermes loads it), and
# ./test_hyperhermes.py: mention gating, the allowlist before any HTTP call
# and across adapter re-creation, the context's trust tags and watermark,
# replies, public-only self-subscription (at connect, to streams created
# later, after a queue expiry), the Zulip tools and the allowlist tool's
# guard, private streams (a topic unlocked by an allowlisted mention only,
# persisted; the tools' gating; a mention from a private stream the bot is
# not in; none/all) and the fixed reply to strangers (rate limits, never to
# bots), against ./fake_zulip.py on loopback. pytest comes
# from the nixpkgs set of the venv's own Python, appended after the venv's
# site-packages so hermes' libraries win. No network, no VM.
{
  pkgs,
  hermesPackage,
  plugin,
}:
let
  pytestPath = hermesPackage.python.pkgs.makePythonPath (
    with hermesPackage.python.pkgs;
    [
      pytest
      pytest-asyncio
    ]
  );
in
pkgs.runCommand "hyperhermes-zulip-plugin-check" { nativeBuildInputs = [ pkgs.patch ]; } ''
  export HOME=$TMPDIR/home HERMES_HOME=$TMPDIR/home/.hermes PYTHONDONTWRITEBYTECODE=1
  # httpx loads the CA bundle at client creation, even for the loopback fake.
  export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
  mkdir -p $HERMES_HOME $TMPDIR/src
  cd $TMPDIR/src
  cp -r ${plugin.src}/tests tests
  chmod -R u+w tests
  patch -p1 < ${./upstream-tests.patch}
  cp ${./test_hyperhermes.py} tests/test_hyperhermes.py
  cp ${./fake_zulip.py} tests/fake_zulip.py
  # conftest.py loads the plugin from ./zulip-platform: the built one.
  ln -s ${plugin} zulip-platform
  ${hermesPackage.hermesVenv}/bin/python3 -c '
  import sys
  sys.path += sys.argv[1].split(":")
  import pytest
  sys.exit(pytest.main(["-v", "-p", "no:cacheprovider", "-W", "ignore::DeprecationWarning", "tests"]))
  ' ${pytestPath} 2>&1 | tee $out
  [ "''${PIPESTATUS[0]}" = 0 ]
''
