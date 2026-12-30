{
  description = "nas home server";

  inputs = {
    flake-parts.url = "github:hercules-ci/flake-parts";
    flake-parts.inputs.nixpkgs-lib.follows = "nixpkgs";
    flake-compat = {
      url = "github:edolstra/flake-compat";
      flake = false;
    };
    # Our own nixpkgs, not spaces': fleet updates (security fixes) land on
    # our schedule. spaces keeps its own pin for its own outputs.
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    nixpkgs-riscv.follows = "nixpkgs";
    # Newer nixpkgs ONLY for the kernel (security fixes the fleet nixpkgs
    # doesn't have yet; modules/nixos/security-fixes/kernel.nix). Moved by
    # the nightly bump (nixpkgs-bump-kernel) when it brings a newer kernel.
    nixpkgs-kernel.url = "github:NixOS/nixpkgs/nixos-unstable-small";

    home-manager.url = "github:nix-community/home-manager";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";

    nixos-hardware.url = "github:nixos/nixos-hardware";
    nixos-hardware.inputs.nixpkgs.follows = "nixpkgs";

    nil.url = "github:oxalica/nil";
    nil.inputs.nixpkgs.follows = "nixpkgs";

    # Nix with parallel chunked substituter downloads (DavHau/nix branch
    # parallel-downloads; see modules/nixos/nix-parallel-downloads.nix).
    nix.url = "github:DavHau/nix/parallel-downloads";
    # nix builds on its own pinned nixpkgs: against nixpkgs 2026-09-22
    # (boost 1.91) its URL-parsing unit tests fail (IPv6 cases).
    nix.inputs.nixpkgs-23-11.follows = "nixpkgs";
    nix.inputs.nixpkgs-regression.follows = "nixpkgs";
    # nix-lazy stays on its own nixpkgs: nix 2.30pre (2025-05) no longer
    # builds against current nixpkgs (mdbook-linkcheck was removed).
    nix-lazy.url = "github:nixos/nix/lazy-trees-v2";

    # Hotfix for #8245 (switch survives an SSH drop); back to main once merged.
    clan-core.url = "git+https://git.clan.lol/clan/clan-core?ref=hotfix/8245-ssh-drop-switch";
    clan-core.inputs.nixpkgs.follows = "nixpkgs";
    clan-core.inputs.disko.follows = "disko";
    clan-core.inputs.flake-parts.follows = "flake-parts";

    disko.url = "github:nix-community/disko";
    disko.inputs.nixpkgs.follows = "nixpkgs";

    nixos-images.url = "github:nix-community/nixos-images";

    srvos.url = "github:nix-community/srvos";
    srvos.inputs.nixpkgs.follows = "nixpkgs";

    nixvim.url = "github:nix-community/nixvim";
    nixvim.inputs.nixpkgs.follows = "nixpkgs";
    nixvim.inputs.flake-parts.follows = "flake-parts";

    nixvirt.url = "github:AshleyYakeley/NixVirt";
    nixvirt.inputs.nixpkgs.follows = "nixpkgs";

    ncro.url = "github:manic-systems/ncro";
    ncro.inputs.nixpkgs.follows = "nixpkgs";

    # external clan services
    ncps.url = "git+https://git.clan.lol/TakodaS/clan-core.git?shallow=1&ref=ncps";
    ncps.flake = false;

    sbox.url = "github:DavHau/sbox";

    # DavHau's fork (branch prune-stale-auto-roots).
    fast-nix-gc.url = "github:DavHau/fast-nix-gc/prune-stale-auto-roots";
    fast-nix-gc.inputs.nixpkgs.follows = "nixpkgs";

    # afk (the omp harness) owns the llm-agents pin, with afk's own lock
    # exactly as Dave tests it: its patch set is written against the omp of
    # ITS llm-agents and nixpkgs. hyperconfig takes llm-agents from afk
    # (herdr, pi and omp-joy too), so an afk bump is one line here. afk's
    # nixpkgs is deliberately not ours: agents track nixpkgs faster than we
    # do (2026-09: omp 18.2.10 needs bun >= 1.3.14).
    afk.url = "github:DavHau/afk/7ea1b673843de2f5d401a5fc2afe6b9126f9aaa0";
    llm-agents.follows = "afk/llm-agents";

    # ntop: nix-native htop (live builds, transfers, store, remotes).
    # Every input is fetchable (no git+file:): som's nightly nixpkgs bump
    # (machines/som) evaluates the fleet from GitHub; local work goes in
    # with --override-input.
    ntop.url = "github:DavHau/ntop";
    ntop.inputs.nixpkgs.follows = "nixpkgs";

    wrappers.url = "github:lassulus/wrappers";
    wrappers.inputs.nixpkgs.follows = "nixpkgs";

    # TeamClaude: pooled Claude subscription gateway on som
    # (modules/nixos/teamclaude-gateway). Versioned here, independently of
    # any other deployment: `nix flake update teamclaude`.
    teamclaude.url = "github:KarpelesLab/teamclaude";
    teamclaude.inputs.nixpkgs.follows = "nixpkgs";

    spaces.url = "git+https://git.geninf.io/spaces/spaces-os";
    # voxtype loads the system's Vulkan ICD (mesa via /run/opengl-driver),
    # which is built against OUR glibc. Built against spaces' older glibc,
    # mesa's libLLVM fails to load (`GLIBC_2.44' not found), ggml-vulkan
    # finds no GPU and whisper falls back to CPU (~90 s per utterance).
    spaces.inputs.voxtype.inputs.nixpkgs.follows = "nixpkgs";
    # Its bare omp/pi (agentHarnesses) from our llm-agents (afk's pin), not
    # spaces' older one: omp 18.3.2 ran on bun 1.4.2, whose bundled brotli
    # has CVE-2026-111497 (decoder overflow, fixed in bun 1.4.4; now omp
    # 18.20.3 on bun 1.4.4).
    spaces.inputs.llm-agents.follows = "llm-agents";

    # The hermes agents (NousResearch hermes-agent) as a library flake of
    # their own (./hyperhermes); som supplies the site data and secrets.
    # Its hermes-agent input builds the agents' package against our
    # nixpkgs. Anything else built from hermes' source takes that same
    # input (inputs.hyperhermes.inputs.hermes-agent).
    hyperhermes.url = "path:./hyperhermes";
    hyperhermes.inputs.nixpkgs.follows = "nixpkgs";

    # SearXNG, the agents' web_search backend, at upstream master instead of
    # nixpkgs' snapshot (weeks behind; engines break against live sites
    # faster than that). Source only: nixpkgs' package builds it
    # (hyperhermes/modules/browser/searxng-package.nix).
    searxng.url = "github:searxng/searxng";
    searxng.flake = false;

    # nbo, the CLI of nixbot (the CI at https://ci.geninf.io), for
    # geninf-space (modules/nixos/spaces/geninf-space.nix).
    nixbot.url = "github:Mic92/nixbot";
    nixbot.inputs.nixpkgs.follows = "nixpkgs";

    cctl.url = "github:allouis/cctl";
    cctl.inputs.nixpkgs.follows = "nixpkgs";

    nix-housing.url = "git+https://codeberg.org/decentstates/nix-housing?ref=latest";
    nix-housing.inputs.nixpkgs.follows = "nixpkgs";

    # The self-hosted Agaves (docs/agave.md, docs/agave-roman.md): upstream
    # agave (our patches:
    # modules/nixos/spaces/agave/patches),
    # from its public read-only mirror of `main` (no key needed: every
    # evaluator, joy's clone included, fetches it). The lock pins the
    # commit; the weekly inputs bump moves it
    # (modules/nixos/infra-space/inputs-bump), reviewing the diff of
    # agave's module.nix and template/modules/agave-tunnel.nix each time
    # (the tunnel runs on every machine). The servers run in
    # spaces on som (modules/nixos/spaces/agave), the
    # tunnel on every machine (modules/nixos/agave-tunnel.nix). nixpkgs,
    # clan-core and llm-agents stay agave's own, as SELF-HOSTING.md asks
    # (its template lock re-roots them; Agave keeps exactly those in its
    # store). Inputs that only its checks and its desktop app use point at
    # this flake instead (`follows = ""`): three are private repositories
    # (marketplace, VM host, tranquil-pds), two are large and unused here.
    agave.url = "git+https://git.geninf.io/agave/agave.git";
    agave.inputs.agave-marketplace.follows = "";
    agave.inputs.agave-vm-host.follows = "";
    agave.inputs.tranquil-pds.follows = "";
    agave.inputs.nix-appimage.follows = "";
    agave.inputs.nixpkgs-x86_64-darwin.follows = "";

  };

  outputs =
    inputs@{
      self,
      flake-parts,
      nixpkgs,
      ...
    }:
    let
      inherit (nixpkgs.lib)
        genAttrs
        ;
      # The checks' nixpkgs, with the fleet's build fixes.
      checkPkgs = nixpkgs.legacyPackages.x86_64-linux.appendOverlays (
        (import ./modules/nixos/nixpkgs-fixes.nix { }).nixpkgs.overlays
        # `<check>.only.<section>`: a VM test's chosen sections, never the check
        ++ [ (import ./hyperhermes/lib/vm-test) ]
      );
    in
    flake-parts.lib.mkFlake { inherit inputs; } {

      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "riscv64-linux"
        "aarch64-darwin"
      ];

      imports = [
        ./modules/flake-parts/all-modules.nix
      ];

      flake.inputs = inputs;

      flake.packages.x86_64-linux.amy-vm = self.nixosConfigurations.amy.config.system.build.vm;
      flake.packages.x86_64-linux.vit-vm = self.nixosConfigurations.vit.config.system.build.vm;
      flake.packages.x86_64-linux.nas-vm = self.nixosConfigurations.nas.config.system.build.vm;

      flake.packages.x86_64-linux.ssh-tpm-agent = import ./modules/nixos/ssh-tpm-agent-package.nix {
        pkgs = nixpkgs.legacyPackages.x86_64-linux;
      };
      flake.packages.x86_64-linux.ssh-tpm-confirm-dialog =
        import ./modules/nixos/ssh-tpm-confirm-dialog.nix
          {
            pkgs = nixpkgs.legacyPackages.x86_64-linux;
          };

      flake.checks.x86_64-linux =
        (genAttrs [
          "amy"
          "bam"
          "cm-pi"
          "nas"
        ] (host: self.nixosConfigurations.${host}.config.system.build.toplevel))
        # The other machines: evaluated, not built (`nix flake check
        # --no-build` and the check itself fail on any eval error; the
        # deploy builds them). The drvPath's context is discarded, so building
        # the check builds nothing of the machine.
        // nixpkgs.lib.mapAttrs' (
          host: _:
          nixpkgs.lib.nameValuePair "eval-${host}" (
            checkPkgs.writeText "eval-${host}" (
              builtins.unsafeDiscardStringContext
                self.nixosConfigurations.${host}.config.system.build.toplevel.drvPath
            )
          )
        ) (genAttrs [ "som" "vit" "edi" "sgp" "joy" "installer" ] (_: null))
        // {
          ssh-tpm-confirm-cache = import ./modules/nixos/ssh-tpm-agent-confirm-test.nix {
            pkgs = checkPkgs;
          };
          # Sandboxed GTK dialog test; its $out also holds the screenshots.
          ssh-tpm-confirm-dialog = import ./modules/nixos/ssh-tpm-confirm-dialog-test.nix {
            pkgs = checkPkgs;
          };
          # greetd's idle restart decision against mocked systemctl/loginctl.
          greetd-idle-restart = import ./modules/nixos/greetd-idle-restart-test.nix {
            pkgs = checkPkgs;
            inherit (self.nixosConfigurations.amy.config.systemd) units;
          };
          # Dave's Firefox (amy's package, headless, offline) offers Thai->English
          # translation on a late-rendering page; amy's and joy's prefs carry it.
          firefox-translations = import ./modules/nixos/firefox-translations/check.nix {
            pkgs = checkPkgs;
            amy = self.nixosConfigurations.amy;
            joy = self.nixosConfigurations.joy;
          };
          niri-terminal-cwd = import ./modules/nixos/niri-terminal-cwd-test.nix {
            pkgs = checkPkgs;
          };
          # amy's Chromium wrapper carries the WebGPU flag (./modules/nixos/packages.nix).
          chromium-webgpu = import ./modules/nixos/chromium-webgpu-check.nix {
            pkgs = checkPkgs;
            amy = self.nixosConfigurations.amy;
          };
          mullvad-egress = import ./modules/nixos/mullvad-egress/test.nix {
            pkgs = checkPkgs;
          };
          # NAT-PMP port forwarding and a tunnel's own resolver, fake provider.
          mullvad-egress-portforward = import ./modules/nixos/mullvad-egress/portforward-test.nix {
            pkgs = checkPkgs;
          };
          # mullvad-egress failover script: relay order and restore, fake `wg`, no VM.
          mullvad-egress-failover = import ./modules/nixos/mullvad-egress/failover-test.nix {
            pkgs = checkPkgs;
          };
          # som's bitmagnet front (modules/nixos/lan-front): Host allowlist, JSON-only
          # GraphQL, the public vhost behind pocket-id.
          bitmagnet = import ./modules/nixos/bitmagnet/test.nix {
            pkgs = checkPkgs;
          };
          # Banned names stay out of bitmagnet's index: count, purge, alert
          # (modules/nixos/bitmagnet/banlist.nix; VM).
          bitmagnet-banlist = import ./modules/nixos/bitmagnet/banlist-test.nix {
            pkgs = checkPkgs;
          };
          # bitmagnet's strict matches of mangled names, and the slow pass over its
          # index: real names, killed and rebooted in between, undone again.
          bitmagnet-rematch = import ./modules/nixos/bitmagnet/rematch-test.nix {
            pkgs = checkPkgs;
          };
          # som's Webtor front: app behind pocket-id, ungated Stremio add-on
          # and signed file links, API-only LAN port.
          webtor = import ./modules/nixos/webtor/test.nix {
            pkgs = checkPkgs;
          };
          # Webtor's services built from source (pkgs/webtor), the native
          # module's packages: every component builds.
          webtor-packages =
            let
              pkgs = checkPkgs;
              webtor = pkgs.callPackage ./pkgs/webtor { };
            in
            pkgs.linkFarm "webtor-packages" (nixpkgs.lib.filterAttrs (_: nixpkgs.lib.isDerivation) webtor);
          # Discover's JS (modules/nixos/webtor/web-ui-discover.patch) and
          # upstream's own JS tests, on the patched web-ui tree
          webtor-web-ui-js = (checkPkgs.callPackage ./pkgs/webtor { }).web-ui.tests.npm;
          # Webtor's vault (pkgs/webtor/vault-partial.patch): files with
          # missing pieces do not keep the others out
          webtor-vault-go = (checkPkgs.callPackage ./pkgs/webtor { }).vault.tests.go;
          # The podman Webtor in a VM: the database in its own dataset, a
          # restart stops postgres cleanly and answers 200 within 60 s.
          webtor-restart = import ./modules/nixos/webtor/restart-test.nix {
            pkgs = checkPkgs;
          };
          # The vault's bucket on bam's NFS share (hyper.webtor.vaultRemote,
          # hyper.webtorVaultServer): 2 GB multipart through the mount as a
          # block clone on the server, unmounted/dead-server behaviour, sweep.
          webtor-vault-remote = import ./modules/nixos/webtor/vault-remote-test.nix {
            pkgs = checkPkgs;
          };
          # bam (the vault's NFS server) down: som's sandboxed units still
          # start, a container slot's share comes back by itself.
          vault-nfs-client = import ./modules/nixos/vault-nfs-client-test {
            pkgs = checkPkgs;
            inherit (inputs) hyperhermes;
          };
          # The native Webtor (hyper.webtor.native) in a VM: every service
          # from source, provision, API/add-on through the front, loopback gate.
          webtor-native = import ./modules/nixos/webtor/native-test.nix {
            pkgs = checkPkgs;
          };
          # AI dubbing: dubd (som) behind Webtor's front + the stub GPU worker
          # (vit): button endpoint, growing HLS, ENDLIST, auth, GPU yield.
          dubbing = import ./modules/nixos/dubbing/test.nix {
            pkgs = checkPkgs;
          };
          # One Nuvio add-on per person (som): setup page behind pocket-id,
          # short links, merged answers, per-person playback, revocation.
          nuvio-addon = import ./modules/nixos/nuvio-addon/test.nix {
            pkgs = checkPkgs;
          };
          # som's Jackett: the real service, key from its var, loopback
          # bind, seeded indexers, the LAN port's Torznab-only allowlist.
          jackett = import ./modules/nixos/jackett/test.nix {
            pkgs = checkPkgs;
          };
          # som's Thai subtitle add-on: stub OpenSubtitles + LLM, list within
          # 2 s, partial then complete .srt, cache, front and egress rules.
          subtitle-ai = import ./modules/nixos/subtitle-ai/test.nix {
            pkgs = checkPkgs;
          };
          # som's Tribler front: read/search allowlist, server-side API key.
          tribler = import ./modules/nixos/tribler/test.nix {
            pkgs = checkPkgs;
          };
          # som's Headwind MDM: vars admin login, pocket-id gate on the admin
          # UI, the signed device API and agent APK without it.
          headwind-mdm = import ./modules/nixos/headwind-mdm/test.nix {
            pkgs = checkPkgs;
            agentApk = self.packages.x86_64-linux.headwind-mdm-agent-apk;
          };
          # Roman's Agave manages his phone there, and no other one.
          headwind-mdm-phone-access = import ./modules/nixos/headwind-mdm/phone-access-test.nix {
            pkgs = checkPkgs;
            inherit inputs;
            agentApk = self.packages.x86_64-linux.headwind-mdm-agent-apk;
          };
          # Roman's own MDM server in his Agave's space, and the phone's way there.
          headwind-mdm-own-server = import ./modules/nixos/headwind-mdm/own-server-test.nix {
            pkgs = checkPkgs;
            inherit inputs;
            agentApk = self.packages.x86_64-linux.headwind-mdm-agent-apk;
          };
          # som's public design editor: guest accounts without a login, save,
          # export, limits, quotas; desktop and phone browser.
          hycanvas = import ./modules/nixos/hycanvas/test.nix {
            pkgs = checkPkgs;
          };
          # som's residential proxy gateway (Evomi) behind Mullvad.
          residential-proxy = import ./modules/nixos/residential-proxy/test.nix {
            pkgs = checkPkgs;
          };
          # amy's IPv6 through som over yggdrasil on v4-only networks.
          v6-fallback = import ./modules/nixos/v6-fallback/test.nix {
            pkgs = checkPkgs;
          };
          # The fallback SSH route (dumbpipe) keeps listening after packets it
          # can't accept; runs edi's serviceConfig.
          p2p-ssh-iroh = import ./modules/nixos/p2p-ssh-iroh/test.nix {
            pkgs = checkPkgs;
            unit =
              self.nixosConfigurations.edi.config.systemd.services.p2p-ssh-iroh-p2p-ssh-iroh.serviceConfig;
          };
          # No connections from a ZeroTier network through a machine.
          zerotier-no-forward = import ./modules/nixos/zerotier-no-forward-test.nix {
            pkgs = checkPkgs;
          };
          # No routes or DNS from other members of a ZeroTier network.
          zerotier-no-ra = import ./modules/nixos/zerotier-no-ra/test.nix {
            pkgs = checkPkgs;
            # with the network controller, which the test needs
            zerotierone = self.nixosConfigurations.edi.config.services.zerotierone.package;
          };
          # Alloy stops before the mesh and within seconds; zerotier-one
          # stops at once and doesn't abort.
          clean-stop = import ./modules/nixos/clean-stop-test {
            pkgs = checkPkgs;
            sgp = self.nixosConfigurations.sgp.config;
            # with the network controller, which the test needs
            controller = self.nixosConfigurations.edi.config.services.zerotierone.package;
          };
          # Patched yggdrasil: a no-transit node carries only its own traffic.
          yggdrasil-no-transit = import ./modules/nixos/yggdrasil/test.nix {
            pkgs = checkPkgs;
          };
          # Patched yggdrasil: peerings survive a lossy high-latency link.
          yggdrasil-peer-timeout = import ./modules/nixos/yggdrasil/test-peer-timeout.nix {
            pkgs = checkPkgs;
          };
          # Patched yggdrasil: a laptop reaches the mesh right after a resume.
          yggdrasil-resume = import ./modules/nixos/yggdrasil/test-resume.nix {
            pkgs = checkPkgs;
          };
          # Patched yggdrasil: a node that moved in the tree is found again.
          yggdrasil-stale-path = import ./modules/nixos/yggdrasil/test-stale-path.nix {
            pkgs = checkPkgs;
          };
          # Patched yggdrasil: only fleet keys become peers, old and new mixed.
          yggdrasil-peer-keys = import ./modules/nixos/yggdrasil/test-peer-keys.nix {
            pkgs = checkPkgs;
          };
          # Patched yggdrasil: one peering per neighbour and underlay.
          yggdrasil-one-peering = import ./modules/nixos/yggdrasil/test-one-peering.nix {
            pkgs = checkPkgs;
          };
          # edi's zt-eu member API (unit test against a stub controller).
          zt-member-api =
            let
              pkgs = checkPkgs;
            in
            pkgs.runCommand "zt-member-api-test" { nativeBuildInputs = [ pkgs.python3 ]; } ''
              cp ${./modules/nixos/zt-member-api/server.py} server.py
              cp ${./modules/nixos/zt-member-api/test.py} test.py
              python3 -W ignore test.py
              touch $out
            '';
          # som's agents kept off Roman's site LANs.
          zt-eu-lan-guard = import ./modules/nixos/zt-eu-lan-guard/test.nix {
            pkgs = checkPkgs;
          };
          # TeamClaude usage pages: som's exporter and edi's ledger.
          monitoring-teamclaude = import ./modules/nixos/monitoring-teamclaude/test.nix {
            pkgs = checkPkgs;
            inherit (self.nixosConfigurations.som.config.services.teamclaude) package;
            teamclaudeRules = builtins.filter (r: nixpkgs.lib.hasPrefix "teamclaude-" r.uid) (
              nixpkgs.lib.concatMap (
                g: g.rules
              ) self.nixosConfigurations.edi.config.services.grafana.provision.alerting.rules.settings.groups
            );
          };
          # OwnTracks reports into HA and the agents' location endpoint.
          owntracks = import ./modules/nixos/owntracks/test.nix {
            pkgs = checkPkgs;
          };
          # The dashboard page "Air quality" in HA, drawn by a real browser.
          ha-air-quality = import ./modules/nixos/ha-air-quality/test.nix {
            pkgs = checkPkgs;
          };
          # cm-pi's HA has the Python packages of the integrations in use.
          cm-pi-home-assistant = import ./machines/cm-pi/home-assistant-test.nix {
            pkgs = checkPkgs;
            inherit (self.nixosConfigurations.cm-pi) config;
          };
          porkbun-records = import ./modules/nixos/porkbun-records/test.nix {
            pkgs = checkPkgs;
          };
          # edi's login proxy and pocket-id: slow, restarting, down, broken.
          oidc-issuer-outage = import ./modules/clan/oidc/test.nix {
            pkgs = checkPkgs;
            inherit (inputs) hyperhermes;
          };
          # bam's Nextcloud: the sign-in's callback works and is not logged.
          nextcloud-callback-log = import ./machines/bam/nextcloud-test.nix {
            pkgs = checkPkgs;
          };
          # Dave's PDS on som: accounts, did:web, password var, port gate.
          atproto-pds = import ./modules/nixos/atproto-pds/test.nix {
            pkgs = checkPkgs;
          };
          # Its pages in Chromium: sign-in, what an app says about itself, CSP.
          atproto-pds-browser = import ./modules/nixos/atproto-pds/browser-test.nix {
            pkgs = checkPkgs;
          };
          # som's loopback gates on ollama and Alloy (per owner uid).
          ollama-loopback-gate = import ./modules/nixos/ollama-test.nix {
            pkgs = checkPkgs;
            alloyGate = self.nixosConfigurations.som.config.networking.nftables.tables.alloy-gate.content;
          };
          per-user-tmp = import ./modules/nixos/per-user-tmp/test.nix {
            pkgs = checkPkgs;
          };
          # LAN scan page (eSCL pull, OCR deu+eng+tha, vault delivery) and
          # the shared USB print queue, against a fake ipp-usb device.
          scan-trigger = import ./modules/nixos/scan-trigger/test.nix {
            pkgs = checkPkgs;
          };
          # A space home moving onto its scratch dataset.
          space-home-migrate = import ./modules/nixos/spaces/home-migrate-test.nix {
            pkgs = checkPkgs;
          };
          entity-storage = import ./modules/nixos/entity-storage/test.nix {
            pkgs = checkPkgs;
          };
          # scratchDirs (vit): idle entries go, used or read ones stay.
          scratch-dirs-age-out = import ./modules/nixos/entity-storage/dirs-test.nix {
            pkgs = checkPkgs;
          };
          # The ext4 backend (vit): project quotas switched on in the
          # initrd, homes tagged in place, limits, first age-out.
          entity-storage-ext4 = import ./modules/nixos/entity-storage/ext4-test.nix {
            pkgs = checkPkgs;
          };
          # Space containers' GUI apps on a Wayland session.
          space-gui = import ./modules/nixos/space-gui/test.nix {
            pkgs = checkPkgs;
          };
          # A live switch that cuts the machine off is restored, then rolled
          # back with a reboot (systemd-boot VM); good switches confirmed.
          self-heal-deploy-guard = import ./modules/nixos/self-heal/test.nix {
            pkgs = checkPkgs;
          };
          # systemd-boot boot counting with the local health gate: a generation
          # that never boots healthy reboots itself twice, then the last good
          # entry boots and stays.
          self-heal-boot-counting = import ./modules/nixos/self-heal/boot-counting-test.nix {
            pkgs = checkPkgs;
          };
          # The boot gate needs real reachability (core units, mesh, an
          # anchor): a generation with broken D-Bus falls back to the last
          # blessed one; a corrupt closure gets no boot entry; a roaming
          # laptop offline is still blessed.
          self-heal-boot-reach = import ./modules/nixos/self-heal/reach-gate-test.nix {
            pkgs = checkPkgs;
          };
          # The runtime watchdog: no action on an upstream outage, staged
          # repair and one reboot on a local fault, the seat warning, the tang
          # peer gate, report-only laptops.
          self-heal-net-watchdog = import ./modules/nixos/self-heal/watchdog-test.nix {
            pkgs = checkPkgs;
          };
          # som reboots fast: every hermes gateway and dashboard unit writes
          # the shutdown budget on stop (hyperhermes shutdownStopBudget),
          # and every nspawn container stops within 30 s
          # (modules/nixos/container-stop.nix). Evaluated from som's config.
          som-stop-bounds =
            let
              pkgs = checkPkgs;
              c = self.nixosConfigurations.som.config;
              svc = c.systemd.services;
              lib = nixpkgs.lib;
              secs = c.hyper.containerStop.seconds;
              agents = builtins.attrNames c.services.hyperhermes.agents;
              gateways = builtins.filter (n: svc ? ${n}) (
                lib.concatMap (a: [ "hermes-agent-${a}" "hermes-dashboard-${a}" ]) agents
              );
              noMarker = builtins.filter (
                n: !(lib.hasInfix "hermes-shutdown-marker" (toString (svc.${n}.serviceConfig.ExecStop or "")))
              ) gateways;
              containers = lib.filterAttrs (n: _: lib.hasPrefix "container@" n && n != "container@") svc;
              slow = lib.filterAttrs (_: u: secs (u.serviceConfig.TimeoutStopSec or 90) > 30) containers;
              report = builtins.toJSON {
                budget = c.services.hyperhermes.shutdownStopBudget;
                gateways = builtins.length gateways;
                inherit noMarker;
                containers = builtins.length (builtins.attrNames containers);
                slow = builtins.attrNames slow;
              };
            in
            assert lib.assertMsg (builtins.length gateways >= 20) "som-stop-bounds: found only ${toString (builtins.length gateways)} hermes units";
            assert lib.assertMsg (noMarker == [ ]) "som-stop-bounds: hermes units without the shutdown marker: ${toString noMarker}";
            assert lib.assertMsg (builtins.length (builtins.attrNames containers) >= 10) "som-stop-bounds: found only a few containers";
            assert lib.assertMsg (slow == { }) "som-stop-bounds: containers stopping slower than 30 s: ${toString (builtins.attrNames slow)}";
            pkgs.writeText "som-stop-bounds" report;
          # The marker som's gateways write on stop, on a real systemd: read by
          # the unprivileged service at SIGTERM during a reboot, absent on a
          # plain restart (hyperhermes/checks/shutdown-marker).
          hermes-shutdown-marker = import "${inputs.hyperhermes}/checks/shutdown-marker" {
            pkgs = checkPkgs;
            marker = nixpkgs.lib.removePrefix "+" self.nixosConfigurations.som.config.systemd.services.hermes-agent-stefan.serviceConfig.ExecStop;
          };
          # Unit tests of the watchdog's tang peer override gate (D19).
          self-heal-peer-gate =
            let
              pkgs = checkPkgs;
            in
            pkgs.runCommandCC "self-heal-peer-gate" { nativeBuildInputs = [ pkgs.python3 ]; } ''
              cp ${./modules/nixos/self-heal/selfheal.py} selfheal.py
              cp ${./modules/nixos/self-heal/selfheal_test.py} selfheal_test.py
              python3 -W ignore -m unittest -v selfheal_test
              cp ${./modules/nixos/self-heal/root-watch.c} root-watch.c
              cp ${./modules/nixos/self-heal/root-watch-test.c} root-watch-test.c
              $CC -Wall -Werror -o "$TMPDIR/peer-rule" root-watch-test.c
              "$TMPDIR/peer-rule"
              touch $out
            '';
          # A hung PID 1 gets the VM reset by its (virtual) hardware watchdog.
          self-heal-hardware-watchdog = import ./modules/nixos/self-heal/hardware-watchdog-test.nix {
            pkgs = checkPkgs;
          };
          # After a boot: planned, failed root, or power cut, on a machine
          # without EFI variables.
          self-heal-boot-report = import ./modules/nixos/self-heal/boot-report-test.nix {
            pkgs = checkPkgs;
          };
          # A slow, busy disk is no hang; one that answers nothing panics the
          # VM, and the next boot reports it.
          self-heal-hang = import ./modules/nixos/self-heal/hang-test.nix {
            pkgs = checkPkgs;
          };
          # The root disk returns errors: one restart, then none before
          # retryAfter unless a boot ended cleanly in between.
          self-heal-root-errors = import ./modules/nixos/self-heal/root-errors-test.nix {
            pkgs = checkPkgs;
          };
          # The same with bam's root, XFS; a fault of its pool restarts nothing.
          self-heal-root-errors-xfs = import ./modules/nixos/self-heal/root-errors-test.nix {
            pkgs = checkPkgs;
            rootFs = "xfs";
          };
          # Emergency/rescue mode: a failing mount reboots after the console
          # countdown; deliberate use (kernel command line, console login,
          # hold) doesn't; the initrd emergency shell takes root's password.
          self-heal-emergency = import ./modules/nixos/self-heal/emergency-test.nix {
            pkgs = checkPkgs;
          };
          user-manager-restart = import ./modules/nixos/user-manager-restart/test.nix {
            pkgs = checkPkgs;
          };
          zfs-keylocation-sync = import ./modules/nixos/zfs-keylocation-sync/test.nix {
            pkgs = checkPkgs;
          };
          # A non-legacy ZFS data pool survives a switch that re-runs its
          # import; nas' former duplicate fileSystems entry entered emergency.
          zfs-double-mount = import ./modules/nixos/zfs-mount-guard/test.nix {
            pkgs = checkPkgs;
          };
          # nas: clevis/tang unlock of pool11/enc and rpool/enc, and nothing
          # writes under them unless mounted (machines/nas/automount).
          nas-enc-guard = import ./machines/nas/automount/test.nix {
            pkgs = checkPkgs;
          };
          # nas's web front: its own sites, Roman's slot behind it, both
          # sides' certificates (machines/nas/slot-web.nix).
          nas-slot-web = import ./machines/nas/slot-web-test.nix {
            pkgs = checkPkgs;
            inherit inputs;
            nas = self.nixosConfigurations.nas.config;
          };
          # nas' real zfs-tang generator binds offline, without a
          # prompt, against the pinned advertisement of the casa tang.
          nas-zfs-tang-bind =
            let
              pkgs = checkPkgs;
              gen = self.nixosConfigurations.nas.config.clan.core.vars.generators.zfs-tang;
            in
            pkgs.runCommand "nas-zfs-tang-bind" { nativeBuildInputs = gen.runtimeInputs; } ''
              export in=$PWD/in out=$PWD/gen
              mkdir -p $in/zfs-key $out
              printf %s not-the-passphrase > $in/zfs-key/passphrase
              (${gen.script}) < /dev/null
              test -s $out/zfs-key.jwe
              touch ${placeholder "out"}
            '';
          # The fleet's mirror of the clan secrets repo.
          clan-secrets-mirror = import ./modules/nixos/clan-secrets-mirror-test.nix {
            pkgs = checkPkgs;
          };
          # restartUnits of clan vars with the age backend, in real switches.
          clan-vars-restart-units = import ./modules/nixos/clan-vars-restart-units-test.nix {
            pkgs = checkPkgs;
          };
          noctalia-anthropic-usage = import ./modules/nixos/noctalia-anthropic-usage/test.nix {
            pkgs = checkPkgs;
          };
          # Voice Unlock phone app's signed payloads/push vs the gateway's.
          voice-unlock-protocol = import ./modules/nixos/voice-gateway/android/protocol-test {
            pkgs = checkPkgs;
          };
          # The voice unlock code on the desktop bar: poller + bar plugin.
          voice-unlock-desk = import ./modules/nixos/voice-gateway/test-desk.nix {
            pkgs = checkPkgs;
          };
          # The TV helper's play action (arguments, stream choice, proof of playback)
          # and the watch pointer's bridge and service on the TV.
          tv-remote = import ./modules/nixos/tv-remote/test.nix {
            pkgs = checkPkgs;
          };
          # The watch's pointer through the units of som and cm-pi, over IPv6,
          # to a TV that speaks adb (VM).
          tv-pointer-chain = import ./modules/nixos/tv-remote/pointer/chain-test.nix {
            pkgs = checkPkgs;
          };
          # The voice bench's deterministic part (cases, Thai numbers, mock
          # HA + aircon script, the voice guards, the brain baseline's loop); the model suite is
          # the app voice-bench (tools/voice-bench).
          voice-bench = (import ./tools/voice-bench {
            pkgs = checkPkgs;
          }).check;
          # The taskbar's reboot-owed check (booted vs current kernel/initrd/modules).
          restart-needed = import ./modules/nixos/restart-needed/test.nix {
            pkgs = checkPkgs;
          };
          # The alert on services that keep dying and being restarted.
          unit-restarts = import ./modules/nixos/unit-restarts/test.nix {
            pkgs = checkPkgs;
          };
          # adb servers leave a paired phone alone until somebody asks (VM).
          adb-auto-connect = import ./modules/nixos/adb-auto-connect/test.nix {
            pkgs = checkPkgs;
          };
          # The Pebble phone app signed without a deploy: only commits of
          # main, no lower versionCode, a deploy never undoes it (VM).
          pebble-release = import ./modules/nixos/pebble-link/test.nix {
            pkgs = checkPkgs;
            unstamped = self.packages.x86_64-linux.pebble-link-apk;
          };
          # Its unit tests that need no Android: whose app an update is, which
          # port is adb's.
          pebble-link-app-units = import ./modules/nixos/pebble-link/android/jvm-test.nix {
            pkgs = checkPkgs;
          };
          # adb through a phone's own connection: strangers, two instances,
          # who reaches the sockets, a phone that vanishes (VM).
          phone-adb = import ./modules/nixos/phone-adb/test.nix {
            pkgs = checkPkgs;
            unstamped = self.packages.x86_64-linux.phone-adb-apk;
          };
          # The same handed to Roman's Agave in its container: his agent uses
          # it, nobody else there, in another space or on the host.
          phone-adb-space = import ./modules/nixos/phone-adb/space-test.nix {
            pkgs = checkPkgs;
            inherit inputs;
          };
          # Its app's unit tests: the port search, adb's messages, the pairing.
          phone-adb-app-units = import ./modules/nixos/phone-adb/android/jvm-test.nix {
            pkgs = checkPkgs;
            inherit (self.packages.x86_64-linux.phone-adb-apk) spake2;
          };
          # auto-deploy's reboot guard: own pending reboot ok, Tang peer's not.
          # The fleet deploy guard (docs/agave.md, "Two deployers"): claims,
          # leases, older revisions and force-pushes against a local main.
          fleet-deploy-guard = import ./modules/nixos/fleet-deploy-guard/test.nix {
            pkgs = checkPkgs;
          };
          # Agave's working copy after a force-push of main (gate,
          # follow-main) and its deploy's push-first step.
          agave-fleet-sync = import ./modules/nixos/spaces/agave-fleet-sync-test.nix {
            pkgs = checkPkgs;
          };
          # Our patches on upstream Agave, by upstream's own Go suite and
          # their tests (the sync while a card waits, the merge notice, a
          # computer whose root has fish as login shell, short outages).
          agave-patches =
            (import ./modules/nixos/spaces/agave/patches {
              inherit inputs;
              system = "x86_64-linux";
            }).check;
          # Agave's tunnel stays up beside our ssh client defaults (VM).
          agave-tunnel = import ./modules/nixos/agave-tunnel-test.nix {
            pkgs = checkPkgs;
            inherit (inputs) agave;
          };
          # Agave's root through its tunnel only, key-only localhost logins
          # (Roman's LAN password intact), the guard as a real pre-switch
          # check (VM).
          agave-fleet-access = import ./modules/nixos/fleet-deploy-guard/access-test.nix {
            pkgs = checkPkgs;
          };
          auto-deploy-unlock = import ./modules/nixos/infra-space/auto-deploy/test.nix {
            pkgs = checkPkgs;
          };
          # A detached som deploy's verdict, collected once, after the
          # switch that restarts the container that started it.
          auto-deploy-collect = import ./modules/nixos/infra-space/auto-deploy/collect-test.nix {
            pkgs = checkPkgs;
          };
          # Deploys build before they take the deploy lock, say whom they wait
          # for, and keep their source and system from the garbage collection.
          auto-deploy-wait = import ./modules/nixos/infra-space/auto-deploy/wait-test.nix {
            pkgs = checkPkgs;
            fastNixGc = inputs.fast-nix-gc.packages.x86_64-linux.default;
          };
          # main's locked inputs stay available when their source is gone.
          flake-inputs = import ./modules/nixos/infra-space/flake-inputs/test.nix {
            pkgs = checkPkgs;
          };
          # An agent job cut off by a container restart or reboot (a som
          # deploy, never held off for it) resumes its own session.
          agent-job-resume = import ./modules/nixos/infra-space/agent-job-resume-test.nix {
            pkgs = checkPkgs;
          };
          # An agent job whose timer fired but whose start a shutdown dropped
          # runs once after the boot, on a real systemd.
          agent-job-lost = import ./modules/nixos/infra-space/agent-job-lost-test.nix {
            pkgs = checkPkgs;
          };
          # The same for the morning brief and the curation; and no brief
          # goes out twice.
          decisions-lost = import ./modules/nixos/infra-space/decisions-lost-test.nix {
            pkgs = checkPkgs;
          };
          # Recurring tasks' freshness exporter (host + nspawn guest) and
          # the alert rule's PromQL against a local Prometheus.
          recurring-tasks = import ./modules/nixos/recurring-tasks/test.nix {
            pkgs = checkPkgs;
          };
          # The laptops' bandwidth-saving mode (units held, yggdrasil cut to
          # edi and back).
          bandwidth-saver = import ./modules/nixos/bandwidth-saver/test.nix {
            pkgs = checkPkgs;
          };
          # bam's storagebox automount errors out instead of hanging.
          storagebox = import ./modules/nixos/storagebox-test.nix {
            pkgs = checkPkgs;
          };
          # Borg backups resume after a client or target reboot/crash;
          # stale repo and cache locks are broken only when nothing holds them.
          borgbackup-resume = import ./modules/nixos/borgbackup-resume/test.nix {
            pkgs = checkPkgs;
          };
          # ipv4-forward's return path into hyperhermes' container slots.
          ipv4-forward-slots = import ./modules/nixos/ipv4-forward-slots-test {
            pkgs = checkPkgs;
            inherit (inputs) hyperhermes;
          };
          # som's agents see images whatever the model: hyperhermes' vision
          # check on som's hermes package and its p0/auxiliary settings
          # (machines/som/hermes-inference.nix).
          hermes-vision =
            let
              hyperhermes = self.nixosConfigurations.som.config.services.hyperhermes;
            in
            import "${inputs.hyperhermes}/checks/vision" {
              pkgs = checkPkgs;
              hermesPackage = hyperhermes.package;
              settings = { inherit (hyperhermes.settings) providers auxiliary; };
            };
          # Only the agent's unit runs its gateway: hyperhermes' managed-unit
          # check on som's hermes package, so a hermes bump that moves the
          # patch's code paths fails here.
          hermes-managed-unit = import "${inputs.hyperhermes}/checks/managed-unit" {
            pkgs = checkPkgs;
            hermesPackage = self.nixosConfigurations.som.config.services.hyperhermes.package;
          };
          # The page with the infra agent's prompts: splitting, masking and
          # escaping, on som's hermes package (it calls hermes' own code, so
          # a hermes bump that moves it fails here).
          prompt-page = import ./modules/nixos/infra-space/prompt-page/test.nix {
            pkgs = checkPkgs;
            hermesPackage = self.nixosConfigurations.som.config.services.hyperhermes.package;
          };
          # hyperhermes' wheel-libs container check with som's own nix
          # (input `nix`, its own nixpkgs): an agent's terminal runs it,
          # which the venv's wheel libraries in the environment broke.
          hermes-wheel-libs = import "${inputs.hyperhermes}/checks/wheel-libs" {
            pkgs = checkPkgs;
            self = inputs.hyperhermes;
            nixPackage = self.nixosConfigurations.som.config.nix.package;
          };
          # Idle afk worktrees deleted daily, git metadata pruned, fresh and
          # owned ones kept, symlinks not followed.
          afk-worktree-age-out = import ./modules/nixos/afk-worktree-age-out/test.nix {
            pkgs = checkPkgs;
          };
          # A user's own skill in ~/.agents/skills survives relinks and
          # switches and afk lists it, on the host and inside sbox.
          afk-user-skills = import ./modules/nixos/afk-user-skills-test.nix {
            pkgs = checkPkgs;
            inherit inputs;
          };
          # infra-space's containers on two members, root on a third machine.
          infra-space = import ./modules/nixos/infra-space/test.nix {
            pkgs = checkPkgs;
            inherit inputs;
          };
          # The infra agent's mailbox and browser on som's host side.
          infra-space-agent-tools = import ./modules/nixos/infra-space/agent-tools-test.nix {
            pkgs = checkPkgs;
            inherit inputs;
          };
          # The named agent spaces beside infra-space on one host (amy), and
          # Dave's herdr machines for them.
          spaces = import ./modules/nixos/spaces/test.nix {
            pkgs = checkPkgs;
            inherit inputs;
          };
          # Watch faces built, tried and applied by Roman's Agave user in its
          # container, on emulated watches.
          pebble-workshop = import ./modules/nixos/pebble-workshop/test.nix {
            pkgs = checkPkgs;
            inherit inputs;
          };
          # The search canary's verdict on a recorded junk and good SearXNG
          # answer (no network).
          searxng-canary = import ./modules/nixos/searxng-canary/test.nix {
            pkgs = checkPkgs;
          };
          # The nightly bump's pre-push guard in a scratch repo, with stubs
          # for GitHub and the prefetch (no network).
          nixpkgs-bump-guard = import ./modules/nixos/infra-space/nixpkgs-bump/guard-test.nix {
            pkgs = checkPkgs;
          };
          # The kernel pin's nightly mover, with recorded kernels-org.json.
          nixpkgs-bump-kernel = import ./modules/nixos/infra-space/nixpkgs-bump/kernel-test.nix {
            pkgs = checkPkgs;
          };
          # The laptop battery's charge limit and its one-time full charge.
          charge-limit = import ./modules/nixos/charge-limit/test.nix {
            pkgs = checkPkgs;
          };
          charge-limit-sysfs = import ./modules/nixos/charge-limit/test.nix {
            pkgs = checkPkgs;
            backend = "sysfs";
          };
          # amy's fan never runs slower than under the EC's own control.
          framework-fan = import ./modules/nixos/framework-fan/test.nix {
            pkgs = checkPkgs;
            fan = self.nixosConfigurations.amy.config.hardware.fw-fanctrl;
          };
          # Laptop battery and temperature metrics, their alert rules.
          laptop-health = import ./modules/nixos/laptop-health/test.nix {
            pkgs = checkPkgs;
          };
          # PostgreSQL's text indexes after a change of the sort order (VM),
          # and the alert rules (modules/nixos/postgres-collation).
          postgres-collation = import ./modules/nixos/postgres-collation/test.nix {
            pkgs = checkPkgs;
          };
          # nixosModules.slot replaces programs with known holes, and only
          # those, in a slot with an older nixpkgs of its own.
          slot-security-fixes = import ./modules/nixos/security-fixes/slot-test.nix {
            pkgs = nixpkgs.legacyPackages.x86_64-linux;
            inherit (self.nixosModules) slot;
            fleet = self.nixosConfigurations.nas.pkgs;
          };
          # Every PostgreSQL database reaches the borg archive (VM), and the
          # alert rule (modules/nixos/postgres-dumps).
          postgres-dumps = import ./modules/nixos/postgres-dumps/test.nix {
            pkgs = checkPkgs;
            inherit (inputs) clan-core;
          };
          # A container slot with a PostgreSQL backed up to another machine and
          # restored (VMs), and the alert rules (modules/nixos/slot-backup).
          slot-backup = import ./modules/nixos/slot-backup/test.nix {
            pkgs = checkPkgs;
            inherit (inputs) hyperhermes;
          };
          # Disk health: smartctl JSON of SAS, SATA, NVMe and a failing disk,
          # the self-test scheduler, alert rules (modules/nixos/disk-health).
          disk-health = import ./modules/nixos/disk-health/test.nix {
            pkgs = checkPkgs;
          };
          # A pool loses disks: the metrics name them by serial.
          disk-health-vm = import ./modules/nixos/disk-health/vm-test.nix {
            pkgs = checkPkgs;
          };
          # som's kernel retries an NVMe request whose DMA mapping failed (VM).
          nvme-dma-map-error = import ./modules/nixos/nvme-dma-map-error/test.nix {
            pkgs = checkPkgs;
            som = self.nixosConfigurations.som;
          };
          # The kernel fixes no 6.18 release has yet (VM).
          kernel-6-18-tcp = import ./modules/nixos/security-fixes/kernel-6.18-tcp/test.nix {
            pkgs = checkPkgs;
            machine = self.nixosConfigurations.vit;
          };
          # The alerts of the kernel check, on test series; the check's own
          # replay of December 2026 runs when its package is built.
          patch-watch-promql = import ./modules/nixos/infra-space/patch-watch/promql-test.nix {
            pkgs = checkPkgs;
          };
          patch-watch = import ./modules/nixos/infra-space/patch-watch/package.nix {
            pkgs = checkPkgs;
          };
          # fsyncs inside nix builds don't reach the pool's log (VM).
          nix-build-scratch = import ./modules/nixos/nix-build-scratch/test.nix {
            pkgs = checkPkgs;
          };
          # The ZFS cache keeps its floor under a job that takes all memory (VM).
          zfs-arc = import ./modules/nixos/zfs-arc/test.nix {
            pkgs = checkPkgs;
          };
          # A hung fsync is recorded with who used the disks (VM), and the
          # alert on som's stalls of 2026-12-28 (modules/nixos/io-stalls).
          io-stalls = import ./modules/nixos/io-stalls/test.nix {
            pkgs = checkPkgs;
          };
          # The alert that names what fills a pool, on test series.
          zfs-growth = import ./modules/nixos/zfs-growth/test.nix {
            pkgs = checkPkgs;
          };
          # nix-daemon workers whose client is gone are reaped, live ones
          # kept; the free-space GC (modules/nixos/fast-nix-gc) collects.
          nix-daemon-reaper = import ./modules/nixos/nix-daemon-reaper/test.nix {
            pkgs = checkPkgs;
            inherit inputs;
          };
          # Links and pins made in a container survive the host's GCs, within
          # their limits; hostile links root nothing.
          guest-gcroots = import ./modules/nixos/guest-gcroots/test.nix {
            pkgs = checkPkgs;
            inherit inputs;
          };
          # infra-space's `nix`: at most 3 heavy runs at once, one of them left
          # for deploys; the rest wait in order (nix-slot: a sequence in one place).
          nix-slots = import ./modules/nixos/infra-space/nix-slots-test.nix {
            pkgs = checkPkgs;
          };
          # Agents' evals and checks on vit: queue, limits, restarts, fallback.
          remote-checks = import ./modules/nixos/remote-checks/test.nix {
            pkgs = checkPkgs;
          };
          remote-checks-vm = import ./modules/nixos/remote-checks/vm-test.nix {
            pkgs = checkPkgs;
          };
          # The bump's no-overlap check against a scratch state.db.
          nixpkgs-bump-busy = import ./modules/nixos/infra-space/nixpkgs-bump/busy-test.nix {
            pkgs = checkPkgs;
          };
          # The weekly inputs bump's pin helper: its unit tests (stubbed
          # network) and its registry against this tree (every fetcher
          # registered, every regex matching once).
          inputs-bump-pins = import ./modules/nixos/infra-space/inputs-bump/test.nix {
            pkgs = checkPkgs;
            src = ./.;
          };
        };
    };
}
