# The public names of hyper.lanFront sites (./default.nix), as plain data
# because two evaluations need it: som's (each site's publicHost must be
# its entry) and the clan inventory (modules/flake-parts/
# nixosConfigurations.nix), which declares the pocket-id client
# `lan-front` with one callback https://<name>/oauth2/callback each.
# Under davhau.com: *.davhau.com points at edi, so each name gets its own
# A/AAAA (to som); names below these would lose the wildcard (RFC 4592).
{
  bitmagnet = "bitmagnet.davhau.com";
  headwind-mdm = "mdm.davhau.com";
  jackett = "jackett.davhau.com";
  subtitle-ai = "subtitles.davhau.com";
  tribler = "tribler.davhau.com";
  webtor = "webtor.davhau.com";
}
