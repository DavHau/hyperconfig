{ config, pkgs, lib, inputs, self, ... }:
{
  imports = [
    inputs.nixos-hardware.nixosModules.framework-amd-ai-300-series
    # Mainline drives the Framework EC since 6.14; the out-of-tree kmod also
    # breaks aggregateModules (no .ko.cer, nixpkgs#575192).
    { hardware.framework.enableKmod = false; }
    inputs.home-manager.nixosModules.home-manager
    ../../modules/nixos/dave.nix
    ../../modules/nixos/laptop.nix
    ../../modules/nixos/user-grmpf.nix
    ../../modules/nixos/home-printer.nix
    ../../modules/nixos/amdgpu.nix
    ../../modules/nixos/llama-swap.nix
    ../../modules/nixos/llama-swap-qwen36-amy.nix
    ../../modules/nixos/llama-swap-k2-horizon-amy.nix
    ../../modules/nixos/bluetooth-resume-fix.nix
    # Wake from standby: the power button locks instead of re-suspending,
    # the AX210 runs the corrected firmware build, and a probe names what
    # blocks the first seconds after a resume.
    ../../modules/nixos/power-key-lock.nix
    ../../modules/nixos/iwlwifi-ax210-firmware.nix
    ../../modules/nixos/resume-stall-probe.nix
    ../../modules/nixos/noctalia-anthropic-usage
    # the voice unlock code in the bar (../../modules/nixos/voice-gateway)
    ../../modules/nixos/voice-gateway/desk.nix
    # living-room aircon in the bar (HA on cm-pi; token var ha-climate-token)
    ../../modules/nixos/ha-climate
    ../../modules/nixos/fw-fanctrl.nix
    ../../modules/nixos/charge-limit
    ../../modules/nixos/amd-powersave-limits.nix
    ../../modules/nixos/powersave-panel-refresh.nix
    ../../modules/nixos/chores-on-ac.nix
    ../../modules/nixos/ledger-live-password.nix
    ../../modules/nixos/vault-nfs-client.nix
    ../../modules/nixos/router-ais.nix
    ../../modules/nixos/router-cm-beryl.nix
    ../../modules/nixos/router-playa-isp.nix
    ../../modules/nixos/esphome-secrets.nix
    # rsync uploads into Wolfgang's hermes workspace on som
    ../../modules/nixos/agent-upload
    ../../modules/nixos/disk-hygiene
    ../../modules/nixos/rust-build-cache.nix
    ../../modules/nixos/cloudflare-warp
    # IPv6 through som over yggdrasil on v4-only networks (WARP wins while on).
    ../../modules/nixos/v6-fallback
    # `bandwidth-saver on|off` (bar button on amy) for slow links.
    ../../modules/nixos/bandwidth-saver
    ../../modules/nixos/houses-grmpf.nix
    # nix-housing needs Landlock ABI 9 (Linux >= 7.1); 6.18 LTS only has ABI 7.
    ../../modules/nixos/kernel-latest-zfs.nix
    ../../modules/nixos/oomd.nix
    # T3 Code, the GUI control plane for agents, with omp (afk) as provider.
    ../../modules/nixos/t3code.nix
    # The fleet-managing container (also on som). Its desktop app is
    # ../../modules/nixos/dave-desktop's (a container of its own).
    ../../modules/nixos/infra-space
    # geninf-space, as on som (same shared keys; modules/nixos/spaces)
    ../../modules/nixos/spaces
    ./disko.nix
  ];

  # 32" 4K desk monitor: open new niri columns at a third of the screen
  # (laptop panel keeps the global 1/2 default). Merged into the
  # displays.kdl snapshot by save-niri-displays; see niri-output-extras.nix.
  niri.outputExtras."Samsung Electric Company LS32D80xU HNBY600016" = ''
    layout {
        default-column-width { proportion 0.33333; }
    }
  '';

  # captive-browser (../../modules/nixos/encrypted-dns.nix) asks the
  # hotspot's DHCP DNS through the wifi card.
  hyper.encryptedDns.captiveInterface = "wlp192s0";

  hyper.infraSpace.enable = true;
  # som's twin (shared keys); its web apps are published from som only.
  # Space homes are agent workspaces: scratch (docs/storage-layout.md).
  hyper.spacesHomeDataset = "zroot/root/nobackup/spaces";
  hyper.spaces.geninf-space = {
    enable = true;
    publish.enable = false;
  };

  # Dave's desktop session here is grmpf's (../../modules/nixos/dave-desktop).
  hyper.daveDesktop.user = "grmpf";
  # Roams and goes offline on purpose (docs/self-heal.md, per-machine policy).
  hyper.selfHeal.roaming = true;
  # Roaming laptop: carries no other machine's yggdrasil traffic
  # (../../modules/nixos/yggdrasil).
  hyper.yggdrasil.noTransit = true;
  hyper.bandwidthSaver.enable = true;
  # The battery swelled (found 2026-12-28, limit was 100 %); the new one is
  # kept off full charge. Before a trip: `charge-full`.
  hyper.chargeLimit.percent = 80;
  hyper.v6Fallback = { enable = true; role = "client"; };
  # amy forwards on purpose (infra-space's NAT), not only for the isolated
  # hermes apps.
  hyper.daveDesktop.restrictForwarding = false;

  networking.extraHosts = "10.0.0.1 127.0.0.0";

  networking.firewall.allowedTCPPorts = [ 8085 ];
  networking.firewall.allowedUDPPorts = [ 8085 ];

  virtualisation.vmVariant = {
    imports = [ ../../modules/nixos/user-dave.nix ];
    users.users.grmpf.hashedPasswordFile = lib.mkForce null;
    users.users.grmpf.hashedPassword = lib.mkForce null;
    users.users.grmpf.initialPassword = "grmpf";

    users.users.dave.hashedPasswordFile = lib.mkForce null;
    users.users.dave.hashedPassword = lib.mkForce null;
    users.users.dave.initialPassword = "dave";

    # virtualisation.qemu.options = [
    #   "-device virtio-vga-gl"
    #   "-display gtk,gl=on"
    # ];
    virtualisation.memorySize = 8192;

    # virtualisation.forwardPorts = [
    #   { from = "host"; host.port = 2222; guest.port = 22; }
    # ];
    services.openssh.enable = true;
    services.openssh.settings.PasswordAuthentication = lib.mkForce true;
    services.openssh.settings.KbdInteractiveAuthentication = lib.mkForce true;
    home-manager.backupFileExtension = "hm-backup";

    # VM (host captures Super) → use Alt as niri's mod-key.
    services.spaces.niri.modKey = "Alt";
  };

  # No hermes microVM here: grmpf's agent moved to som (hermes agent joe,
  # machines/som/hermes-agents.nix). The spaces desktop profile defaults it
  # on; its state vault under /var/lib/hermes-microvm stays on disk.
  services.hermes-microvm.enable = false;

  # No podman or docker here (dave.nix's virtualisation.nix turns them on
  # for vit, podman also for som): nothing declared on amy runs containers,
  # and both weigh on the closure amy fetches over hotel Wi-Fi. Their
  # compose tools and the `dco` alias follow these options.
  virtualisation.podman.enable = lib.mkForce false;
  virtualisation.docker.rootless.enable = lib.mkForce false;

  # dave (clan users role) has no declared uid and on-disk got 1001 (grmpf
  # took 1000 first). Pin both so any tool that rebuilds the user DB from the
  # declarative config (userborn, fresh install) can never hand dave 1000
  # and collide with grmpf's 1000, which owns grmpf's files on disk.
  # amy-specific: on other machines dave may legitimately be 1000.
  users.users.grmpf.uid = 1000;
  users.users.dave.uid = 1001;
  # Consequence for the vault NFS export (sec=sys): uid 1000 from amy is
  # `dave` on bam, so grmpf - not amy's dave - is the principal that owns
  # files on /vault. Give grmpf the `vault` read-write group (vault-nfs-client.nix only
  # adds dave); the client sends its own gid list, so membership must be
  # local.
  users.users.grmpf.extraGroups = [ "vault" ];

  # amy roams: away from home bam is unreachable, and the shared client's
  # `hard` mount (vault-nfs-client.nix) then parks every caller (df, the
  # noctalia bar) in D state for good. softerr fails calls with ETIMEDOUT
  # instead; accepted cost: a write that times out may be lost or partially
  # applied on bam. TCP backs off linearly by timeo per retry, so defaults
  # (timeo=600, retrans=2) would still block ~6 min; timeo=50, retrans=1
  # fails after 5 s + 10 s. mount-timeout caps the automount attempt itself
  # (systemd default 90 s, during which the triggering process blocks).
  # The list merges with the module's options.
  fileSystems."/vault".options = [
    "softerr"
    "timeo=50"
    "retrans=1"
    "x-systemd.mount-timeout=10s"
  ];

  # required by zfs
  networking.hostId = "5eb1bf28";

  # Disable USB autosuspend for Intel AX210 Bluetooth — prevents adapter
  # from powering down shortly after boot (firmware load race on new card).
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="8087", ATTR{idProduct}=="0032", ATTR{power/autosuspend_delay_ms}="-1"
  '';

  system.stateVersion = "19.03"; # Did you read the comment?

  # Roman's laptop computer-a on zt-eu (admitted in
  # ../../modules/flake-parts/nixosConfigurations.nix): Dave drops files
  # there as roman (`scp f roman-laptop:`); Roman's ~/fleet holds Dave's key.
  programs.ssh.extraConfig = ''
    Host roman-laptop
      HostName fde6:a1d6:5b10:ba50:2499:9349:278f:6f8c
      User roman
      KexAlgorithms mlkem768x25519-sha256,sntrup761x25519-sha512
  '';
  programs.ssh.knownHosts.roman-laptop = {
    hostNames = [ "roman-laptop" "fde6:a1d6:5b10:ba50:2499:9349:278f:6f8c" "10.194.0.128" ];
    publicKey = (import ../../modules/nixos/users/roman-keys.nix).computer-a-host;
  };
}
