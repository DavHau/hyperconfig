{config, lib, inputs, modulesPath, pkgs, ...}: {
  imports = [
    (inputs.nixos-hardware + "/starfive/visionfive/v2")
    ../../modules/nixos/common.nix
    ../../modules/nixos/common-tools.nix
    ../../modules/nixos/sbox.nix
    ../../modules/nixos/riscv64.nix
    ./home-assistant.nix
    # The living-room TV over adb for HA and the voice agent.
    ../../modules/nixos/tv-remote/home-assistant.nix
    ../../modules/nixos/tv-remote/mouse.nix
    # and an arrow on it, moved by the arm with the watch.
    ../../modules/nixos/tv-remote/pointer
    # hermes as HA's conversation agent (../../modules/nixos/voice-gateway).
    ../../modules/nixos/voice-gateway/cm-pi.nix
    # OwnTracks from Dave's phone, and his location for two agents.
    ../../modules/nixos/owntracks/home-assistant.nix
    # The dashboard page "Air quality".
    ../../modules/nixos/ha-air-quality
  ];

  # TODO: remove this once fixed in nixpkgs
  programs.fish.enable = lib.mkForce false;
  documentation.nixos.enable = false;

  nixpkgs.hostPlatform = "riscv64-linux";
  clan.core.networking.targetHost= "root@cm-pi.local";
  # clan.core.networking.buildHost= "root@cm-pi.local";

  # The VisionFive 2 loads no linux-firmware file (none in five boots'
  # kernel logs; its only USB device is the Zigbee dongle, cdc_acm): the
  # board firmware lives in SPI flash (nixos-hardware's firmware.nix).
  # ../../modules/nixos/firmware-only.nix
  hyper.firmwareOnly = [ ];
  hyper.diskHealth.enable = false; # an SD card only, no SMART

  # The board's watchdog takes at most 357 s; systemd's 10 min were refused,
  # so a hanging restart had none (modules/nixos/self-heal/hardware-watchdog.nix).
  hyper.selfHeal.hardwareWatchdog.reboot = "350s";
  # Nobody pings it during the last sync and up to 180 s of killing. By
  # default 20 % of the RAM (1.4 GB) may wait for the SD card; 256 MiB fit
  # into the rest down to 1.6 MB/s.
  boot.kernel.sysctl."vm.dirty_bytes" = 256 * 1024 * 1024;
  boot.kernel.sysctl."vm.dirty_background_bytes" = 64 * 1024 * 1024;

  # No EFI variables. The JH7110 shows its RAM (0x40000000-0x23fffffff) again
  # at +0x400000000, uncached (its manual, "System Memory Map": DDR for
  # system port).
  hyper.selfHeal.bootReport = {
    ramLogAddress = "0x230000000";
    uncachedOffset = "0x400000000";
  };

  system.stateVersion = "25.05";
  systemd.tpm2.enable = false;
  boot.initrd.systemd.tpm2.enable = false;

  nixpkgs.pkgs = import inputs.nixpkgs-riscv {
    system = "x86_64-linux";
    crossSystem = "riscv64-linux";
    # config.contentAddressedByDefault = true;
  };

  # The overlay applies to every package set, native ones included: the
  # changes below only touch the cross (x86_64 -> riscv64) set, so the
  # native packages stay the cached ones.
  nixpkgs.overlays = [(self: super: let
    cross = super.stdenv.buildPlatform.config != super.stdenv.hostPlatform.config;
    ifCross = pkg: f: if cross then f pkg else pkg;
  in {
    nixos-facter = self.hello;
    # screen = self.hello;

    # Build-only tools from the build platform (cached on cache.nixos.org)
    # instead of cross-built from source:
    # - bpftool (BPF skeletons at build time): the spliced default needs a
    #   from-source binutils with all targets (~1 build-hour).
    # - Alloy's web UI is arch-independent JS; cross-building it builds
    #   nodejs for riscv64.
    # importd (machinectl pull/import, unused) pulls in gnupg; sysupdate
    # (off) needs importd, so it goes too (meson couples them).
    systemd = ifCross super.systemd (p: p.override {
      bpftools = self.pkgsBuildBuild.bpftools;
      withImportd = false;
      withSysupdate = false;
    });
    networkmanager = ifCross super.networkmanager (p: p.override {
      bpftools = self.pkgsBuildBuild.bpftools;
    });
    grafana-alloy = ifCross super.grafana-alloy (p: p.overrideAttrs {
      frontend = self.pkgsBuildBuild.grafana-alloy.frontend;
    });

    # valgrind 3.28's configure runs a test program, which a cross build
    # cannot; libdrm wants it only for debugging annotations.
    libdrm = ifCross super.libdrm (p: p.override { withValgrind = false; });

    # nano 9.4's gnulib does not declare close() where it replaces open(), as
    # it does in a cross build: https://github.com/NixOS/nixpkgs/pull/607261
    nano = ifCross super.nano (p: if p.version != "9.4" || (p.patches or [ ]) != [ ] then p else p.overrideAttrs {
      patches = [
        (self.fetchpatch {
          url = "https://github.com/coreutils/gnulib/commit/c73ea2687f88759a7f68f6f8a881b458b85520bd.patch";
          includes = [ "lib/open.c" ];
          hash = "sha256-Ncrg7cMrudB7D2OsGuKuQZ15PN3FgO6UVPU9CXHgqAY=";
        })
      ];
    });

    # leancrypto (ML-KEM and ML-DSA, in nixpkgs' gnutls since 2026-12) does
    # not cross-build in this nixpkgs. Delete this once nixpkgs-unstable has
    # https://github.com/NixOS/nixpkgs/pull/607043 (merged 2026-12-25).
    gnutls = ifCross super.gnutls (p: p.override { withLeancrypto = false; });

    # Cross builds run no tests, but home-assistant's `requirementsTest`
    # (a structured attr, kept with doCheck = false) still makes the test
    # deps inputs: hassfest among them, whose cross build fails its
    # runtime-deps check (ruff). overrideAttrs, not overridePythonAttrs:
    # the NixOS module calls `.override` on the result.
    home-assistant = ifCross super.home-assistant (p: p.overrideAttrs {
      requirementsTest = [ ];
    });

    # pynacl and pycares propagate their build-platform cffi (x86_64
    # python3, ~360 MiB) into the runtime closure; only their own builds
    # need it. The riscv64 cffi stays a runtime dependency.
    pythonPackagesExtensions = super.pythonPackagesExtensions ++ lib.optional cross
      (pyself: pysuper: lib.genAttrs [ "pynacl" "pycares" ] (name:
        pysuper.${name}.overridePythonAttrs (old: {
          nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ (old.propagatedNativeBuildInputs or [ ]);
          propagatedNativeBuildInputs = [ ];
        })));
  })];

  # One systemd: link these against the module's patched systemd.package
  # instead of building the unpatched pkgs.systemd as well (their input is
  # systemdLibs since nixpkgs 2026-11 and 2026-12).
  services.dbus.brokerPackage = pkgs.dbus-broker.override { systemdLibs = config.systemd.package; };
  services.zram-generator.package = pkgs.zram-generator.override { systemdLibs = config.systemd.package; };

  # Headless: no docs, man pages or default packages (perl, strace);
  # less to cross-compile.
  documentation.enable = false;
  documentation.man.enable = false;
  environment.defaultPackages = [ ];
  environment.stub-ld.enable = false;
  system.tools.nixos-option.enable = false;
  system.tools.nixos-generate-config.enable = false;

  # clan.core.networking.targetHost= "root@[${config.clan.core.facts.services.zerotier.public.zerotier-ip.value}]";

  image.modules.starfive2 = ({config, ...}: {
    imports = [
      "${inputs.nixos-hardware}/starfive/visionfive/v2/sd-image.nix"
      # (modulesPath + "/installer/sd-card/sd-image.nix")
    ];
    disabledModules = [
      ./hardware-configuration.nix
      "${modulesPath}/profiles/base.nix"
    ];
    # sdImage.compressImage = false;
    # system.build.image = config.system.build.sdImage;
  });
}
