{ config, pkgs, lib, inputs, self, ... }:
{
  imports = [
    inputs.nixos-hardware.nixosModules.asus-zephyrus-gu605cw
    ../../modules/nixos/dave.nix
    ../../modules/nixos/laptop.nix
    ../../modules/nixos/user-dave.nix
    ./disko.nix
    ../../modules/nixos/nvidia.nix
    ../../modules/nixos/vault-nfs-client.nix
    ../../modules/nixos/home-printer.nix
    ../../modules/nixos/hermes-agents-gpu-host.nix
    ../../modules/nixos/webcam-snap
    ../../modules/nixos/captchakraken-server.nix
    ../../modules/nixos/ocr-server
    ../../modules/nixos/wyoming-local-speech
    ../../modules/nixos/users/stefan-vault.nix
    ../../modules/nixos/tang-server.nix
    ../../modules/nixos/luks-unlock
    ../../modules/nixos/initrd-wifi.nix
    ../../modules/nixos/initrd-ssh.nix
  ];

  # vit and som unlock each other at boot (../../modules/nixos/tang-client.nix);
  # vit's root is LUKS, so its Tang keys are at rest encrypted.
  hyper.tangServer = {
    enable = true;
    interface = "wlo1";
    address = "fe80::7a6e:2";
  };
  hyper.tangClient = {
    servers = [ "som" ];
    interface = "wlo1";
  };
  hyper.luksUnlock.name = "cryptusb";
  # Boot gate (docs/self-heal.md): restart only while som's Tang answers; no gateway until vit's NM Wi-Fi is proven login-free.
  hyper.selfHeal.bootHealth = { tangPeers = [ { address = "fe80::7a6e:1"; dev = "wlo1"; } ]; requireGateway = false; };

  # Local STT/TTS for Home Assistant on cm-pi (iGPU + CPU, never the NVIDIA card).
  hyper.wyomingLocalSpeech.enable = true;
  # No soundbar output (Dave, 2026-12-01): vit's Bluetooth link kept
  # taking Dave's Samsung soundbar away from the TV. Replies play on the
  # Voice PE; the bar is untrusted on vit. Re-enable with
  # hyper.wyomingLocalSpeech.btSpeaker.mac = "B8:B4:09:E3:AE:19".

  # Recovery while vit waits for its passphrase: `clan-unlock vit` (ssh into
  # the initrd at its fixed link-local address, through som).
  hyper.initrdSsh.enable = true;
  hyper.unlockTarget = {
    address = "fe80::7a6e:2";
    initrdNetwork = "30-initrd-wifi";
    lanInterface = "wlo1";
    via = "som";
  };

  # Intel BE201 (8086:7740): iwlwifi with the iwlmld op-mode on this kernel.
  hyper.initrdWifi = {
    enable = true;
    interface = "wlo1";
    modules = [ "iwlwifi" "iwlmld" ];
    unloadModules = [ "iwlmld" "iwlwifi" ];
    # The kernel asks for the top-level name, a link into intel/iwlwifi/;
    # the initrd copy keeps links as links, so take both.
    firmware = [
      "iwlwifi-bz-b0-fm-c0-101.ucode"
      "intel/iwlwifi/iwlwifi-bz-b0-fm-c0-101.ucode"
    ];
  };

  # Enable all hardware support
  hardware.enableAllHardware = true;

  # Kernel >= 6.18.38 triggers a correctable-AER error storm on the RTS525A
  # card reader link (0000:2c:00.0) when ASPM L0s/L1 is active, livelocking
  # boot before the LUKS prompt. Disabling ASPM stops the errors at the
  # source (verified on 26.11 gen 78). Revisit on future kernel bumps.
  # (Alternative: disable the SD card reader in BIOS, which kills the storm
  # at the device.)
  #
  # nvme_core.default_ps_max_latency_us=0: 2026-07-21 freeze diagnosis. The
  # WD PC SN5000S (15b7:5036, DRAM-less Sandisk controller) loses completion
  # interrupts chronically — every boot logs "nvme0: I/O tag N timeout,
  # completion polled" (17x in one 35-min boot). Sibling controllers
  # SN530/SN550 (15b7:5008/5009) carry NVME_QUIRK_BROKEN_MSI /
  # NVME_QUIRK_NO_DEEPEST_PS in mainline; 5036 has no quirk as of 6.18.38.
  # The drive's APST table drops to PS3 after 100ms idle and PS4 after 2s;
  # ps_max_latency_us=0 disables APST entirely so the controller stays in
  # operational states. Costs ~2W idle; relax to 5500 (allows PS3/PS4, blocks
  # PS5) if stability holds and battery matters.
  #
  # nmi_watchdog: hard-lockup detector (2026-07-20 freeze mitigation below).
  #
  # intel_idle.max_cstate=1: 2026-07-24 freeze root cause, second iteration.
  # After the VMD-off + BIOS 311 fix the NVMe lost-interrupt timeouts are
  # gone (0 in three boots), yet the daily hard freeze persisted with a NEW
  # signature: journal stops mid-stream with zero kernel output, pstore
  # empty (so hung_task_panic never fired — not an I/O wedge), and the 30s
  # iTCO watchdog never reset the box (TCO timer stops ticking in deep
  # package idle on S0ix-era platforms). All three deaths (Jul 22 17:02,
  # Jul 23 12:30, Jul 23 21:30) happened while llama-swap was IDLE (1.3h,
  # 3.7h, 3min after the last request) — never under load. This matches the
  # community-documented Arrow Lake-H idle hard-hang: Ultra 9 285H + Arc
  # 140T machines (ThinkPad T14p 2025, GU605CW itself on the ROG forum)
  # freeze at idle/display-off, power button is the only recovery, and
  # capping C-states is the verified workaround; reportedly fixed on
  # kernel >= 6.19.8. Cap to C1: blocks the deep package states (PC8/PC10)
  # the SoC dies in. Costs a few W at idle — acceptable for an always-on
  # inference box on AC. Revisit (drop the cap) after moving to kernel 6.19+.
  boot.kernelParams = [
    "pcie_aspm=off"
    "nmi_watchdog=1"
    "nvme_core.default_ps_max_latency_us=0"
    "intel_idle.max_cstate=1"
  ];

  # 2026-07-20/21: repeated hard freezes, first diagnosed as NVMe controller
  # hang behind Intel VMD (chronic lost-interrupt timeouts). Fixed 2026-07-23
  # via BIOS: VMD disabled (NVMe now plain 0000:02:00.0) + BIOS 310 -> 311.
  # That fix held (no nvme timeouts since) but freezes continued — see the
  # 2026-07-24 Arrow Lake idle C-state diagnosis above.
  #
  # vit is the GPU box the hermes agents run jobs on, so a hang takes it
  # offline until someone walks to the machine. Self-recover
  # where possible: hardware watchdog (iTCO, 30 s, fleet-wide from
  # modules/nixos/self-heal/hardware-watchdog.nix) reboots a wedged kernel,
  # hung tasks
  # (D-state > 120s) escalate to a panic, hard/soft lockups panic too
  # (2026-07-24: they defaulted to backtrace-and-continue, which on a dead
  # console is indistinguishable from a hang), and kernel.panic reboots 10s
  # after any panic so the box cycles instead of sitting at a dead console.
  # Panics land in efi-pstore (/sys/fs/pstore) for post-mortem.
  boot.kernel.sysctl = {
    "kernel.hung_task_timeout_secs" = 120;
    "kernel.hung_task_panic" = 1;
    "kernel.hardlockup_panic" = 1;
    "kernel.softlockup_panic" = 1;
    "kernel.panic" = 10;
  };
  # Compute-box duty: sleeping breaks vit.d for every consumer, and the
  # resume path is the prime suspect for the freeze. This machine is a
  # laptop, but it must not sleep — lid close no longer suspends.
  systemd.targets.sleep.enable = false;
  systemd.targets.suspend.enable = false;
  systemd.targets.hibernate.enable = false;
  systemd.targets.hybrid-sleep.enable = false;

  # The spaces desktop profile defaults hermes-microvm, llama-swap and
  # ollama on. vit runs none of them: it is the GPU box the som agents
  # ssh into, and dave has no declared uid (hermes-microvm asserts one).
  services.hermes-microvm.enable = false;
  services.llama-swap.enable = false;
  services.ollama.enable = lib.mkForce false;

  # Belt-and-braces on top of the disabled sleep targets above: logind's
  # default HandleLidSwitch=suspend still fires a (failing) suspend attempt
  # on every lid close. Ignore the lid switch entirely — closed lid never
  # suspends or powers off, on AC, battery, or docked.
  services.logind.settings.Login = {
    HandleLidSwitch = "ignore";
    HandleLidSwitchExternalPower = "ignore";
    HandleLidSwitchDocked = "ignore";
  };

  # vit sits open in front of the living-room TV, webcam on the screen:
  # dave-hermes takes stills of it (`ssh vit.d webcam-snap > tv.jpg`) and
  # blanks the panel (`vit-screen off`); ../../modules/nixos/webcam-snap.
  # The colour camera by USB path: by-id's video-index0 is the IR sensor.
  hyper.webcamSnap = {
    enable = true;
    users = [ "dave-hermes" ];
    device = "/dev/v4l/by-path/pci-0000:00:14.0-usb-0:7:1.0-video-index0";
  };

  # Turn off the "Slash" LED array on the back of the lid. asusd (enabled by
  # the nixos-hardware gu605cw module) owns the ledbar, but the NixOS asusd
  # module has no declarative slash.ron option, so apply it via asusctl at
  # boot. `slash set --disable` kills the runtime animation (asusctl 6.5 moved
  # the flags under the `set` subcommand); the show-on-* flags are
  # firmware-persisted and cover boot/shutdown/sleep/low-battery, where the
  # lid would otherwise still light up outside asusd's control.
  systemd.services.disable-slash-led = {
    description = "Disable the lid Slash LED array";
    wantedBy = [ "multi-user.target" ];
    wants = [ "asusd.service" ];
    after = [ "asusd.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.concatStringsSep " " [
        "${config.services.asusd.package}/bin/asusctl slash set --disable"
        "--show-on-boot false"
        "--show-on-shutdown false"
        "--show-on-sleep false"
        "--show-on-battery false"
        "--show-battery-warning false"
      ];
    };
  };

  # dGPU power envelope. The firmware boots the RTX 5080 at its 100 W TGP
  # with Dynamic Boost at the 5 W minimum and a 75 C boost-temperature
  # target; nvidia-smi -pl is refused on this laptop, but the ASUS WMI
  # knobs are writable. 25 W extra boost / 87 C target is the top of the
  # firmware range (2026-09-10: 85 W @ 1.9 GHz -> 105 W @ 2.4 GHz under
  # llama-server load). vit sits on its 200 W supply and never runs on
  # battery (sleep is disabled above). nvidia-powerd (hardware.nvidia.
  # dynamicBoost, nvidia.nix) applies the boost budget at runtime.
  systemd.tmpfiles.rules = [
    "w /sys/devices/platform/asus-nb-wmi/nv_dynamic_boost - - - - 25"
    "w /sys/devices/platform/asus-nb-wmi/nv_temp_target - - - - 87"
  ];

  # sbox (the agent sandbox on amy) binds ~/.ssh/id_ed25519_github1 over
  # ~/.ssh/id_ed25519 (modules/nixos/sbox.nix), so this is the sandbox's
  # default identity. Root here, and only here: vit is the inference box the
  # agent operates (llama-swap, model fetches, freeze post-mortems); the
  # clan-wide `sshd` authorizedKeys stay limited to dave's own keys.
  #
  # NOTE: sshd here reads ONLY /etc/ssh/authorized_keys.d/%u — spaces'
  # modules/nixos/default.nix (in the spaces input) mkForces services.openssh.authorizedKeysFiles
  # to that single path (authorizedKeysInHomedir itself is still true, but
  # its "%h/.ssh/authorized_keys" entry is overridden away). A key
  # hand-appended to /root/.ssh/authorized_keys is silently ignored.
  users.users.root.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIM7ptVA/R16UvtWJD3VfJUWdEL2nzonoFRz2Na6lg+UU agent@amy"
  ];

  # VM settings
  virtualisation.vmVariant = {
    users.users.dave.hashedPasswordFile = lib.mkForce null;
    users.users.dave.hashedPassword = lib.mkForce "$6$4PW3Q8YUR5.aep1m$fbCWXV2Lfuo53gE0Pz7BZo7V4AgRq6O6dWZ47vnzzgZsUuh7q389xzlSW9ku0SGP2kfMQhJ3BVasp01/NplRx/";  # dave

    # Display, memory, cores and the 2222->22 forward come from spaces'
    # vm-debug (a second forward of the same port would clash in qemu).
    services.openssh.enable = true;
    # spaces' vm-debug wants password login in the VM, ssh.nix forbids it.
    services.openssh.settings.PasswordAuthentication = lib.mkForce true;
    # No initrd to reach and no wifi card; their initrd secrets need a
    # bootloader that appends them, which the VM does not have.
    hyper.initrdSsh.enable = lib.mkForce false;
    hyper.initrdWifi.enable = lib.mkForce false;
    home-manager.backupFileExtension = "hm-backup";

    # VM (host captures Super) → use Alt as niri's mod-key.
    services.spaces.niri.modKey = "Alt";
  };

  system.stateVersion = "25.11";
}
