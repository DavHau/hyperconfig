# Dave's desktop package set (./dave.nix): CLI and GUI tools, the patched
# no-tabs Firefox (../../pkgs/firefox-no-tabs). Use `infra-unused`
# (./exec-usage) before adding to or pruning this list.
{ config, lib, pkgs, inputs, ... }:
let
  docker = config.virtualisation.docker.enable || config.virtualisation.docker.rootless.enable;
  podman = config.virtualisation.podman.enable;
  # WebGPU: Chromium on Linux exposes navigator.gpu but requestAdapter()
  # returns null until its Vulkan backend is on; with it, pages and
  # workers get the real GPU (amy: amd/rdna-3 via radv). Measured on amy
  # (Chromium 159, niri Wayland): canvas frames reach the compositor,
  # WebGL and video playback unchanged; --enable-unsafe-webgpu is not
  # needed (alone it only gives the SwiftShader CPU fallback). Chromium
  # logs "'--ozone-platform=wayland' is not compatible with Vulkan" but
  # keeps compositing through GL. With NIXOS_OZONE_WL set (none of
  # dave.nix's machines does) the wrapper adds its own --enable-features
  # first and this later one wins (measured), dropping
  # WaylandWindowDecorations: list both here then. Not on NVIDIA (vit):
  # untested there.
  # Check: checks.chromium-webgpu (./chromium-webgpu-check.nix).
  chromium' =
    if lib.elem "nvidia" config.services.xserver.videoDrivers then
      pkgs.chromium
    else
      pkgs.chromium.override { commandLineArgs = "--enable-features=Vulkan"; };
in
{
  environment.systemPackages = with pkgs; [
    signal-desktop
    # default tools
    wget vim killall file pv gptfdisk screen tmux gnumake python3 jq fx eza
    # version control
    gti gitg github-cli tig ghq h github-cli lazygit git-absorb jjui
    # search
    ripgrep nix-index
    # default tools crazy editions
    bat fd sl
    # network tools
    iodine macchanger mosh nmap sipcalc sshpass sshuttle traceroute wireguard-tools
    # compression tools
    lz4 pxz zip unzip
    # system analysis
    baobab bmon btop s-tui pciutils powertop usbutils lsof dool sysprof nvme-cli
    # nix tools
    comma nix-output-monitor nix-prefetch-git nixos-generators nix-tree nix-diff cntr
    inputs.nil.packages.x86_64-linux.nil nix-init nix-fast-build
    # fs tools
    sshfs-fuse ranger mc
    # penetration tools
    aircrack-ng
    # i3 dependencies
    brightnessctl playerctl
    # other utils
    udiskie  # automatically mount stuff
    # formatters
    alejandra
    # appimage
    appimage-run
    # clan
    inputs.clan-core.packages.x86_64-linux.clan-cli
    # AI
    ollama
    # python
    ruff
    # show community maintained examples for linux commands
    cheat
    # man
    man-pages
    # serial console for hardware debugging
    minicom
    # AI
    # aider-chat-full

    delta
    lsd

    # GUI tools
    arandr  # configure monitors
    # blender  # graphics software
    # ark  # archive viewer/extractor
    # kcalc  # calculator
    httpie  # make http requests
    flameshot  # screen shot + recording
    # psensor  # watch Sensors
    gparted  # partitioning
    # sqlitebrowser  # browser for sqlite
    pavucontrol  # audio settings
    # editors
    # file manager
    filezilla nautilus eog
    # browser
    (wrapFirefox (callPackage ../../pkgs/firefox-no-tabs { }) { }) chromium'
    # media viewer
    vlc freetube
    # graphical tools
    # darktable
    # 3d tools
    # freecad
    # messengers
    ferdium  # all chat apps in one program
    # torrent
    deluge
    # gaming
    moonlight-qt
    # VPN
    mullvad-vpn proton-vpn
    # wallets
    ledger-live-desktop
    # edit PDF files
    xournalpp
  ]
  # Compose tools only where their runtime is on (amy has neither).
  ++ lib.optional docker docker-compose
  ++ lib.optional podman podman-compose
  ++ lib.optional (docker || podman) arion;

  # programs.nix-ld.enable = true;
  programs.vim.enable = true;
  programs.vim.defaultEditor = true;
  programs.steam.enable = true;
  # AirDrop-alike file transfer; opens tcp+udp 53317 for discovery/receiving
  programs.localsend.enable = true;
  hardware.ledger.enable = true;
  services.fwupd.enable = true;
  # services.smokeping.enable = true;
  services.usbmuxd.enable = true;
  services.udisks2.enable = true;
  services.localtimed.enable = true;
  services.geoclue2.enable = true;
  # programs.starship.enable = true;
  # services.nscd.enableNsncd = true;
  # services.unifi.enable = true;

  services.hardware.bolt.enable = true;
}
