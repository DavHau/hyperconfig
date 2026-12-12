# Tribler (BitTorrent client with its own metadata/discovery network,
# IPv8), headless core + web UI, for som's ../../modules/nixos/tribler.
# Own package next to nixpkgs' `tribler` (same recipe, its package.nix)
# because nixpkgs marks 8.4.3 broken: the release does not run on
# libtorrent 2.1 (nixpkgs' default; upstream issue 9108), so this one is
# built against libtorrent-rasterbar-2_0_x (its 509 unit tests pass). The
# src pin is followed by the weekly inputs bump
# (../../modules/nixos/infra-space/inputs-bump/pins.json, id `tribler`):
# a new release moves `version`, the src hash and the web UI's
# `npmDepsHash` (placeholder, the build says the real one). Retire this file
# once nixpkgs' tribler is unbroken and current.
#
# postPatch also turns the content discovery community's fixed gossip
# constants into environment knobs (TRIBLER_CD_*; unset = upstream's
# values), so the module can tune discovery throughput without a fork;
# substituteInPlace --replace-fail stops the build if a release changes
# those lines.
#
# It also fixes receiving with the tunnel community off: ipv8-rust-tunnels'
# socket hands a datagram to Python only if its community prefix is in a
# Rust-side list, which the endpoint pushes only from `setup_tunnels`
# (tunnel community) or for listeners added after `open()`. The
# communities register before `open()`, so without the tunnel community
# every IPv8 packet was dropped as "unknown prefix" (0 peers, total_down
# 0). Session.start pushes the prefixes once IPv8 is up.
{
  lib,
  buildNpmPackage,
  fetchFromGitHub,
  nodejs_24,
  python3,
  libtorrent-rasterbar-2_0_x,
}:
let
  version = "8.4.3";

  src = fetchFromGitHub {
    owner = "tribler";
    repo = "Tribler";
    tag = "v${version}";
    hash = "sha256-5ykIQBvYKzGn9toXb2248ulvh22fJlE0mNQkilkWRYo=";
  };

  python = python3.override {
    self = python;
    packageOverrides = self: _super: {
      libtorrent-rasterbar =
        (self.toPythonModule (libtorrent-rasterbar-2_0_x.override { python3 = self.python; })).python;
    };
  };

  webui = buildNpmPackage {
    inherit version;
    nodejs = nodejs_24;
    pname = "tribler-webui";
    src = "${src}/src/tribler/ui";
    npmDepsHash = "sha256-3VS2E7YFI2UHWv8zbExR+i+SuLvq70mDaObDqYMIgP0=";
    npmPackFlags = [ "--ignore-scripts" ];
    NODE_OPTIONS = "--openssl-legacy-provider";
    dontNpmBuild = true;
    dontNpmInstall = true;
    installPhase = ''
      mkdir -p $out
      cp -prd ./* $out/
      cd $out
      npm install
      npm run build
    '';
  };
in
python.pkgs.buildPythonApplication {
  inherit version src;
  pname = "tribler";
  pyproject = true;

  build-system = [ python.pkgs.setuptools ];

  # requirements.txt (pystray: imported only with the tray icon; the
  # service runs --server).
  dependencies = with python.pkgs; [
    configobj
    ipv8-rust-tunnels
    libtorrent-rasterbar
    lz4
    pillow
    pony
    pyipv8
    pystray
    cx-freeze
    requests
  ];

  nativeCheckInputs = [ python.pkgs.pytestCheckHook ];

  postPatch = ''
    substituteInPlace build/setup.py --replace-fail '"tribler=tribler.run:main"' '"tribler=tribler.run:main_sync"'
    substituteInPlace src/run_tribler.py --replace-fail 'if __name__ == "__main__":' 'def main_sync():'
    substituteInPlace build/win/build.py --replace-fail "if {'setup.py', 'bdist_wheel'}.issubset(sys.argv):" "if True:"
    rm -r src/tribler/ui
    ln -s ${webui} src/tribler/ui

    # Discovery knobs (see the header).
    substituteInPlace src/tribler/core/content_discovery/community.py \
      --replace-fail 'import heapq' 'import heapq
    import os' \
      --replace-fail 'random_torrent_interval: float = 5  # seconds' \
        'random_torrent_interval: float = float(os.environ.get("TRIBLER_CD_GOSSIP_INTERVAL", "5"))' \
      --replace-fail 'max_query_peers: int = 20' \
        'max_query_peers: int = int(os.environ.get("TRIBLER_CD_QUERY_PEERS", "20"))
        max_peers: int = int(os.environ.get("TRIBLER_CD_MAX_PEERS", "30"))' \
      --replace-fail 'random.sample(peers, min(len(peers), 5))' \
        'random.sample(peers, min(len(peers), int(os.environ.get("TRIBLER_CD_HEALTH_REQUESTS", "5"))))'
    substituteInPlace src/tribler/core/components.py \
      --replace-fail 'return [(RandomWalk, {}, 20)]' \
        'import os
            return [(RandomWalk, {}, int(os.environ.get("TRIBLER_WALK_PEERS", "20")))]'

    # Receive without the tunnel community (see the header).
    substituteInPlace src/tribler/core/session.py \
      --replace-fail 'await self.ipv8.start()' 'await self.ipv8.start()
            if self.rust_endpoint and self.rust_endpoint.is_open():
                self.rust_endpoint.rust_ep.set_prefixes(list(self.rust_endpoint._prefix_map.keys()))'
  '';

  buildPhase = ''
    runHook preBuild
    export GITHUB_TAG=v${version}
    python3 build/debian/update_metainfo.py
    python3 build/setup.py bdist_wheel
    runHook postBuild
  '';

  postInstall = ''
    ln -s ${webui} $out/${python.sitePackages}/tribler/ui
  '';

  # As nixpkgs: these suites are outdated upstream.
  disabledTestPaths = [
    "src/tribler/test_unit/core/content_discovery/restapi/"
    "src/tribler/test_unit/core/database/restapi/"
    "src/tribler/test_unit/core/libtorrent/restapi/"
    "src/tribler/test_unit/core/restapi/"
    "src/tribler/test_unit/core/versioning/restapi/"
  ];
  disabledTests = [
    "test_request_for_version"
    "test_establish_connection"
    "test_tracker_test_error_resolve"
    "test_get_default_fallback"
    "test_get_default_fallback_half_tree"
    "test_get_set_explicit"
  ];

  passthru = {
    inherit python webui;
  };

  meta = {
    description = "Tribler headless core and web UI, on libtorrent 2.0";
    homepage = "https://www.tribler.org/";
    license = lib.licenses.gpl3;
    mainProgram = "tribler";
    platforms = lib.platforms.linux;
  };
}
