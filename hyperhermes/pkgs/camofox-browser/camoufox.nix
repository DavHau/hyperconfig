# The browser build camofox-browser drives: the last one before the
# Camoucat rename, not ../camoufox/browser.nix's default. From 159 on the
# browser no longer humanizes input (it left for the Python and TypeScript
# drivers), and the camoufox npm package, camofox-browser's launcher (0.5.9 in
# 1.20.0), still only sets the browser's `humanize` config, which 159 ignores: every
# click of the agents, the Turnstile tick included, would arrive as one
# straight jump. Move it once camofox-browser humanizes in the driver.
{ callPackage }:
callPackage ../camoufox/browser.nix {
  name = "camoufox";
  version = "158.0.1-beta.41";
  hash = "sha256-Py6x0EUfpY5F5D5V9eYYFWUGl5GuYMBXTwzrHwE0HDM=";
}
