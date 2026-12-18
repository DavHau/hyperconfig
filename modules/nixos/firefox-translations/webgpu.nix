# Firefox prefs that turn on WebGPU (`navigator.gpu`) in Dave's Firefox.
#
# Why: Firefox 162 ships WebGPU on Windows and macOS only; on Linux the
# API stays behind `dom.webgpu.enabled` (default false), so pages that
# need it (dave-hermes' web build on port 33500: "Missing required:
# WebGPU") see no `navigator.gpu` at all. Dave confirmed that setting
# this pref by hand plus a restart made that page work on amy (Radeon
# 880M/890M, Mesa radv via Vulkan).
#
# Only this pref: no GPU-blocklist override and no sandbox change; the
# adapter came up on amy without them. user.js re-applies it at every
# start, so it also survives a profile reset.
#
# Plain data, used by ../../home-manager/firefox.nix (profile user.js on
# amy, som, vit) and ./default.nix (system policy on joy); checked by
# ./check.nix (checks.x86_64-linux.firefox-translations, webgpu part:
# ./webgpu_check.py).
{
  "dom.webgpu.enabled" = true;
}
