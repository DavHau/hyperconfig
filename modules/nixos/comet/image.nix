# Comet's container image: registry digest (som pulls it at start) and the
# same image as a fixed-output tarball for ./test.nix. ghcr publishes no
# release tags for Comet (only `latest` and sha-<commit>), so the pin is a
# commit's image; move both values together (inputs-bump pins.json
# `comet`, frozen: bumped by hand with the recipe there).
{
  # upstream v2.59.0 = revision a3b75ecb..., the image's
  # org.opencontainers.image.revision; ../../../pkgs/comet builds that commit
  # (the native Comet, ./native.nix) and needs its source hash moved too
  version = "2.59.0";
  rev = "a3b75ecbefc494747c30ab484ff86c07c61585f0";
  name = "ghcr.io/g0ldyy/comet";
  digest = "sha256:3dcb2b1802bcc45ea9c1f1206088985baa88a8321ab3cb3408976356bfa8bbb3";
  # dockerTools.pullImage of the amd64 image of that index, tagged latest
  hash = "sha256-bJcCqQvkHg054pSu9upoDbv+NzyYwrrC7/7VKTzHZ1Q=";
}
