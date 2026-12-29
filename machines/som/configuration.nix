# AM5 desktop, iGPU only. Hardware detail lives in ./facter.json.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
{
  imports = [
    # som's features, first so that their definitions merge where they
    # did when they were inline here; the modules they configure are
    # imported below.
    ./infra-space.nix
    ./unlock.nix
    ./exposure.nix
    ./container-slots.nix
    ./egress.nix
    # DNS for hyperhermes' exposure.dnsRecords (mapped below).
    ../../modules/nixos/porkbun-records
    ../../modules/nixos/screen-relay.nix
    inputs.nixos-hardware.nixosModules.common-cpu-amd
    inputs.nixos-hardware.nixosModules.common-cpu-amd-pstate
    inputs.nixos-hardware.nixosModules.common-gpu-amd
    inputs.nixos-hardware.nixosModules.common-pc-ssd
    ../../modules/nixos/dave.nix
    ../../modules/nixos/user-dave.nix
    ../../modules/nixos/amdgpu.nix
    ../../modules/nixos/zfs-remote-unlock
    ../../modules/nixos/tang-server.nix
    ./disko.nix
    ./storage.nix
    ./self-heal.nix
    ./memory-priorities.nix
    ./swap.nix
    ./v6-fallback.nix
    ../../modules/nixos/vault-nfs-client.nix
    ../../modules/nixos/users/hsjobeki-vault.nix
    ./hermes-agents.nix
    # Voice PE -> hermes (the voice agent, trusted mode -> infra agent).
    ../../modules/nixos/voice-gateway
    ../../modules/nixos/voice-sophon
    # roman's MCP into Roman's two Home Assistant instances.
    ./roman-home-assistant.nix
    # roman's ESPHome builds and OTA uploads for those instances' devices.
    ./roman-esphome.nix
    # roman's own client of edi's zt-eu member API.
    ./roman-zt-member-api.nix
    # Pointers to Roman's home LANs for roman and dave-hermes.
    ./home-networks-agents.nix
    ./stefan-pq.nix
    # Claude subscription OAuth for every agent (enabled in ./hermes-agents.nix).
    inputs.hyperhermes.nixosModules.claude-auth
    # lego through the local encrypted resolver: the home router intercepts
    # plaintext DNS.
    ../../modules/nixos/acme-local-resolver.nix
    ../../modules/nixos/public-ipv6-token.nix
    # Kodi web password of the living-room TV (deploy = false).
    ../../modules/nixos/tv-kodi-web.nix
    ../../modules/nixos/bitmagnet
    ../../modules/nixos/tribler
    ./webtor.nix ./headwind-mdm.nix ./jackett.nix ./hycanvas.nix ./pebble-link.nix ./pebble-link-roman.nix ./headwind-mdm-access-roman.nix ./headwind-mdm-roman.nix
    ../../modules/nixos/linger-normal-users.nix
    ../../modules/nixos/user-manager-restart
    ../../modules/nixos/rgb-off.nix
    ../../modules/nixos/cooler-lcd
    ../../modules/nixos/ipv4-forward.nix
    # Container slots (generic) and every agent's own slot.
    inputs.hyperhermes.nixosModules.slots
    ../../modules/nixos/mullvad-egress
    # Only roman of the agents reaches Roman's site LANs (below).
    ../../modules/nixos/zt-eu-lan-guard
    ../../modules/nixos/web-bench-mullvad.nix
    ../../modules/nixos/zfs-ephemeral-tmp.nix
    ../../modules/nixos/zfs-arc-max.nix
    ../../modules/nixos/per-user-tmp
    # git-lfs and LFS over SSH (git-lfs-transfer) for every user and agent.
    ../../modules/nixos/git-lfs.nix
    inputs.hyperhermes.nixosModules.mail
    # Pooled Claude subscription gateway, https://teamclaude.davhau.com/.
    ../../modules/nixos/teamclaude-gateway
    ./atproto-pds.nix
    # Strict sandbox and internet-only fetchers: this daemon builds for
    # untrusted agents, slots and remote clients.
    ../../modules/nixos/nix-sandbox-strict.nix
    # Tool caches and package stores into ~/.cache (scratch), for the
    # sessions and the hermes agents.
    ../../modules/nixos/toolchain-cache-dirs
    # Per-user backed-up home and scratch datasets
    # (docs/superpowers/specs/2026-11-05-som-entity-storage-design.md).
    ../../modules/nixos/entity-storage
    # Cargo intermediates into ~/.cache (scratch) instead of ./target in
    # the backed-up home, and their hourly GC (disk-hygiene).
    ../../modules/nixos/rust-build-cache.nix
    ../../modules/nixos/disk-hygiene
    # The fleet-managing container (also on amy).
    ../../modules/nixos/infra-space
    # Agent spaces for other projects (geninf-space), none a fleet
    # admin; Dave reaches them from his desktops (dave-desktop/).
    ../../modules/nixos/spaces
    # their web apps at https://<port>.<space>.davhau.fyi/, behind the
    # agents' serve-port login
    ../../modules/nixos/spaces/publish.nix
  ];

  # som forwards for much more than the isolated hermes apps (container
  # slots, agents, spaces, infra-space, ipv4-forward, mullvad egress).
  hyper.daveDesktop.restrictForwarding = false;

  # Public IPv4 38.89.142.76, borrowed from sgp through a WireGuard tunnel
  # (../../modules/nixos/ipv4-forward.nix); this firewall still decides which
  # ports answer.
  hyper.ipv4Forward.role = "backend";

  # r8169 is the only NIC that matters; the initrd needs it to be reachable
  # for unlock (../../modules/nixos/zfs-remote-unlock, wired only).
  boot.initrd.availableKernelModules = [ "r8169" ];

  # The 1 GiB ESP holds one ~80 MiB initrd per distinct generation; with no
  # cap ~100 entries kept 13 of them and filled it.
  boot.loader.systemd-boot.configurationLimit = 20;

  # The ARC had grown to ~19 GiB of the 64 GiB, more than any slot.
  hyper.zfsArcMax = 14 * 1024 * 1024 * 1024;

  # Room the kernel reclaims from last; see slots.asof.memoryLow in
  # ./container-slots.nix. MemoryLow= protects only as far as every
  # ancestor cgroup has it.
  systemd.slices.machine.sliceConfig.MemoryLow = "6G";

  # No docker here: a rootless daemon per user for what was one user's
  # leftover Terminal-Bench images (115G, wiped 2026-11-05). Podman stays,
  # daemonless.
  virtualisation.docker.rootless.enable = lib.mkForce false;

  # No io_uring for anyone: a frequent source of kernel privilege
  # escalations, and som holds keys that are root on the whole fleet
  # while untrusted agents run on it. Its users here (node's libuv,
  # stalwart) fall back to plain syscalls; the hyperhermes hardening and
  # mail checks run with this set.
  boot.kernel.sysctl."kernel.io_uring_disabled" = 2;

  hyper.toolchainCacheDirs.enable = true;
  # Headless: disk-hygiene's desktop notification has no display to go to
  # (and would fail in every lingering user's manager); the Grafana pool
  # and quota alerts cover som.
  systemd.user.services.zpool-capacity-alert.enable = false;

  # No fleet `agent` account here: unused on som (no logins), its 109G
  # deleted 2026-11-06.
  hyper.agentUser.enable = false;

  # Home Assistant's Voice PE (cm-pi) answered by hermes
  # (../../modules/nixos/voice-gateway).
  hyper.voiceGateway = {
    enable = true;
    satelliteDevices = [ "67f6de17d7a7b7a5afcde9177c493418" ];
    satelliteEntity = "assist_satellite.home_assistant_voice_09fcea_assist_satellite";
  };
  # Sophon-Realtime v2 (inference) in front of it, ask_hermes -> the
  # gateway's untrusted path (../../modules/nixos/voice-sophon,
  # ../../docs/voice-sophon-v2.md). deviceListener: the Voice PE on the
  # va_client firmware (locations/home/esphome/voice-pe-realtime.yaml)
  # at ws://192.168.8.20:8790/v1/device, only from the Voice PE: its DHCP
  # reservation on the Beryl (home-networks/sites.nix `voice-pe`, the one
  # source; `nix run .#home-dhcp-apply` puts it on the router) and the
  # SLAAC address its MAC forms; .20 is outside the pool (.100-.249).
  hyper.voiceSophon = {
    enable = true;
    sophonForward.enable = true;
    deviceListener = {
      enable = true;
      interface = "br0";
      networkdUnit = "40-br0";
      # = home-networks/sites.nix localDns (router DNS): keep in step
      address = "192.168.8.20/24";
      # allowedSources and the voice-pe-not-connected probe's MAC from it
      device = (import ../../home-networks { inherit lib; }).homeDevice "voice-pe";
    };
  };

  # Users move over one at a time: list one, deploy, then
  # `entity-storage-migrate <user>` (../../modules/nixos/entity-storage).
  # Every hermes agent is listed by ./hermes-agents.nix with the defaults;
  # only the logins that are no agents and the agents' quota overrides
  # are here.
  hyper.entityStorage = {
    enable = true;
    users = {
      # Logins are refused while entity-storage-migrate copies a home.
      adam.homeQuota = "30G";
      dave = { };
      # hermes/workspace (~25G) stays backed up; omd2's rebuildable data
      # moved to ~/scratch (2026-11-07).
      dave-hermes.homeQuota = "40G";
      hsjobeki = { };
      # 22.8G when moved over (hermes/workspace): room until joe sorts it.
      joe.homeQuota = "30G";
      nixremote = { };
    };
  };

  # The router's DHCP/RA DNS stays unused: lookups go through
  # ../../modules/nixos/encrypted-dns.nix.
  hyper.encryptedDns.networkdUplinks = [ "40-br0" ];
  # No wifi on this desktop: it sits on the LAN cable. The AX210 stays
  # unbound (no wlan0, no supplicant, no initrd PSK); nixos-facter's
  # wlan0 network unit just never matches.
  boot.blacklistedKernelModules = [ "iwlwifi" ];

  # Firmware this desktop loads (../../modules/nixos/firmware-only.nix),
  # from its PCI/USB ids and the drivers' firmware names: the Raphael iGPU
  # (amdgpu: GC 10.3.6, PSP 13.0.5, SDMA 5.2.6, VCN 3.1.2, DCN 3.1.5; also
  # in the initrd), the RTL8125B (r8169, also the initrd's unlock NIC), the
  # AX210's Bluetooth half (btintel; Intel platform 55 variant 23, the
  # same chip amy loads ibt-0041-0041 for). The AX210's wifi half stays
  # unbound (above), so no iwlwifi files.
  hyper.firmwareOnly = [
    "amdgpu/gc_10_3_6_*"
    "amdgpu/psp_13_0_5_*"
    "amdgpu/sdma_5_2_6*"
    "amdgpu/vcn_3_1_2*"
    "amdgpu/dcn_3_1_5_*"
    "rtl_nic/rtl8125b-*"
    "intel/ibt-0041-0041.*"
  ];
  hardware.cpu.amd.updateMicrocode = true;

  # Fans/water block (on the board's ARGB headers) and RAM LEDs dark.
  hyper.rgbOff.colorfulArgb = true;

  # Thermalright AIO LCD (0416:5302); its port is cut 22:00-07:00
  # (../../modules/nixos/cooler-lcd).
  hyper.coolerLcd.usbPort = "1-0:1.0/usb1-port8";

  # The spaces desktop profile defaults llama-swap on, which registers a
  # local provider in every harness's models.yml (omp-common.nix) and in the
  # hermes settings, and omp picks it as the first-run default. som's iGPU
  # is not a brain; p0 is (./hermes-inference.nix). Off, as on vit.
  services.llama-swap.enable = false;

  # LAN fronts (../../modules/nixos/lan-front) of bitmagnet (:3333) and Tribler (:3336),
  # also public behind pocket-id (its public-hosts.nix); indexes are churn: unbacked.
  hyper.lanFront = { lanInterface = "br0";
    hostNames = [ "som.lan" "som" "localhost" "127.0.0.1" "[::1]" "10.235.0.1" "192.168.8.176" "192.168.8.20" ]; };
  hyper.bitmagnet = { enable = true; dataset = "zroot/root/nobackup/bitmagnet"; publicHost = "bitmagnet.davhau.com"; };
  hyper.tribler = { enable = true; dataset = "zroot/root/nobackup/tribler"; publicHost = "tribler.davhau.com"; };

  system.stateVersion = "25.11";
}
