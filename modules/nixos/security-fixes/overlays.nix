# Package overlays for security fixes (../security-fixes.nix
# applies them on every machine, ../spaces/host.nix in every space's guest):
# version overrides and upstream patches (./<name>.patch) for a CVE, nothing
# else. A list of overlays:
#
#   [
#     (final: prev: {
#       foo = prev.foo.overrideAttrs (o: {
#         patches = (o.patches or [ ]) ++ [ ./CVE-2026-12345.patch ];
#       });
#     })
#   ]
[
  # vim < 9.2.1608, CVE-2026-160591: opening a crafted text file runs its
  # author's commands (key codes set from a modeline; on by default for
  # everyone but root). 9.2.1611 also has CVE-2026-160589, -160590, -160592,
  # -160593 and -160641 (2026-12-27). A no-op once nixpkgs is as new: drop it.
  (
    final: prev:
    let
      version = "9.2.1611";
      fixed = {
        inherit version;
        src = final.fetchFromGitHub {
          owner = "vim";
          repo = "vim";
          tag = "v${version}";
          hash = "sha256-tQCYrjRXctailxTlWv6udPcjF8iYyqFEYxY7DC8E148=";
        };
      };
      bump = p: if final.lib.versionOlder p.version version then p.overrideAttrs fixed else p;
    in
    {
      vim = bump prev.vim;
      vim-full = bump prev.vim-full;
    }
  )
]
