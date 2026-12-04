# dropbear-pq: Dropbear built as an ssh server whose ONLY key exchanges are
# the post-quantum hybrids mlkem768x25519-sha256 and
# sntrup761x25519-sha512(@openssh.com) (Dropbear >= 2025.87). Every
# classical kex (curve25519, ECDH, DH groups) is compiled out, so a client
# cannot negotiate down to one: there is nothing to negotiate. Keys only
# (password auth compiled out), no forwarding of any kind, no inetd mode,
# ed25519/ECDSA keys (RSA and DSS out).
#
# One multi-call binary `dropbearmulti` (`dropbearmulti dropbear ...`,
# `dropbearmulti dropbearkey ...`). Built for the site routers
# (../../home-networks/sites.nix `pqSsh`), which run it beside their stock
# dropbear: ../../modules/flake-parts/apps.site-routers-apply.nix builds it
# static for aarch64-musl and installs it with ../../home-networks/apply.py;
# its check `dropbear-pq` runs a native build against OpenSSH.
{ dropbear }:
dropbear.overrideAttrs (old: {
  pname = "dropbear-pq";

  # Dropbear's Makefile picks up localoptions.h in the build dir; it
  # overrides default_options.h (whose defines are #ifndef-guarded).
  postPatch = (old.postPatch or "") + ''
    cat > localoptions.h <<'EOF'
    #define DROPBEAR_MLKEM768 1
    #define DROPBEAR_SNTRUP761 1
    #define DROPBEAR_CURVE25519 0
    #define DROPBEAR_ECDH 0
    #define DROPBEAR_DH_GROUP1 0
    #define DROPBEAR_DH_GROUP14_SHA1 0
    #define DROPBEAR_DH_GROUP14_SHA256 0
    #define DROPBEAR_DH_GROUP16 0
    #define DROPBEAR_SVR_PASSWORD_AUTH 0
    #define DROPBEAR_SVR_LOCALTCPFWD 0
    #define DROPBEAR_SVR_REMOTETCPFWD 0
    #define DROPBEAR_SVR_LOCALSTREAMFWD 0
    #define DROPBEAR_SVR_REMOTESTREAMFWD 0
    #define DROPBEAR_SVR_AGENTFWD 0
    #define DROPBEAR_X11FWD 0
    #define DROPBEAR_RSA 0
    #define DROPBEAR_DSS 0
    #define INETD_MODE 0
    EOF
  '';

  preConfigure = ''
    makeFlagsArray=(
      VPATH=$(cat $NIX_CC/nix-support/orig-libc)/lib
      MULTI=1
      PROGRAMS="dropbear dropbearkey"
    )
  '';

  postInstall = "";

  # The binary must offer no classical kex at all (and the PQ ones).
  doInstallCheck = false;
  postFixup = (old.postFixup or "") + ''
    b=$out/bin/dropbearmulti
    grep -q mlkem768x25519-sha256 $b
    grep -q sntrup761x25519-sha512 $b
    for k in curve25519-sha256 ecdh-sha2-nistp diffie-hellman-group; do
      if grep -q "$k" $b; then echo "dropbear-pq: $k compiled in" >&2; exit 1; fi
    done
  '';

  meta = old.meta // {
    description = "Dropbear ssh server with post-quantum key exchange only";
    mainProgram = "dropbearmulti";
  };
})
