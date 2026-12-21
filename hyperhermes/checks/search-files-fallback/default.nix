# Offline check of ../../modules/core/patches/hermes-search-files-substring-fallback.patch
# on the patched hermes package: a filename search for a bare word with no
# match retries it as *word*; a regex-looking pattern with no match gets a
# glob hint; globs and exact names are unchanged. Plus the existing filename
# search tests it must not break. ripgrep is on PATH (the tests skip without
# it), and the run fails if any of them skipped.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-search-files-fallback-check";
  nativeBuildInputs = [
    pkgs.ripgrep
    pkgs.findutils
  ];
  tests = [
    "tests/tools/test_search_filename_substring_fallback.py"
    "tests/tools/test_search_filename_hidden_dirs.py"
  ];
  extra = ''
    if grep -Eq "[0-9]+ skipped" $out; then echo "a test skipped (rg missing?)"; exit 1; fi
  '';
}
