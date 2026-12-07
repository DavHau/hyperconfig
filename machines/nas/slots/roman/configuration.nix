# Roman's container slot on nas: the system inside it. Seeded once by
# hyperconfig (machines/nas/container-slots.nix, initialSystem/initialConfig); from then on it is Roman's own:
# edit /etc/nixos here and `nixos-rebuild switch --flake /etc/nixos#roman`
# (as root: `sudo -i`). Keep sshd, the slot module and eth0's addresses and
# routes, or you lock yourself (and your agents) out.
{ lib, pkgs, ... }:
{
  # nixosModules.slot (from flake.nix): nspawn guest, sshd with the host's
  # root keys file and the host key nas pins for its clients.
  networking.hostName = "roman";

  # eth0 on casa's LAN, next to nas. The v4 default route goes through nas
  # (192.168.20.2): ssh from the internet reaches this slot through nas's
  # port forward, and its replies must pass nas again to be translated
  # back. Private destinations (zt-eu, the other sites) go straight to the
  # casa router, as they come from it (nas has a zt-eu leg of its own and
  # would answer around the router). IPv6 (casa ULA) takes the router's RAs.
  networking.useDHCP = false;
  networking.useNetworkd = true;
  # nas copies a resolv.conf in at every start (container-slots `dns`).
  services.resolved.enable = false;
  systemd.network.networks."10-eth0" = {
    matchConfig.Name = "eth0";
    address = [
      "192.168.20.12/24"
      "fd99:a769:4eae::5107:1/64"
    ];
    routes = [
      { Gateway = "192.168.20.2"; }
    ]
    ++ map (d: {
      Destination = d;
      Gateway = "192.168.20.1";
    }) [
      "10.0.0.0/8"
      "172.16.0.0/12"
      "192.168.0.0/16"
      "100.64.0.0/10"
    ];
    networkConfig.IPv6AcceptRA = true;
    linkConfig.RequiredForOnline = "no";
  };
  # nas forwards back out the interface it came from; an ICMP redirect
  # would send replies around it.
  boot.kernel.sysctl."net.ipv4.conf.all.accept_redirects" = 0;
  boot.kernel.sysctl."net.ipv4.conf.default.accept_redirects" = 0;
  boot.kernel.sysctl."net.ipv6.conf.all.accept_redirects" = 0;

  users.mutableUsers = true;
  # Same ids as Roman's account on nas: the home's files keep their owner.
  users.users.roman = {
    isNormalUser = true;
    uid = 1002;
    group = "users";
    extraGroups = [ "wheel" ];
    home = "/home/roman";
    createHome = false;
    # His agents' keys (hermes on som, hosted Agave) are kept by nas in
    # /var/lib/container-slot/managed/authorized_keys.roman (below).
  };
  security.sudo.wheelNeedsPassword = true;
  # The path his clients used on nas (KDE/sshfs bookmarks) keeps working.
  systemd.tmpfiles.rules = [ "L+ /pool11/enc/data/home/roman - - - - /home/roman" ];

  # Roman's nas password (nas's clan var nas-user-password-roman, also the
  # web file browser's) as his login password here, handed in by the host
  # as a credential and applied at every boot.
  systemd.services.roman-password = {
    description = "Roman's password from the host";
    wantedBy = [ "multi-user.target" ];
    before = [ "sshd.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      LoadCredential = "roman-password-hash";
    };
    script = ''
      h=$(${pkgs.coreutils}/bin/cat "$CREDENTIALS_DIRECTORY/roman-password-hash")
      printf 'roman:%s\n' "$h" | ${pkgs.shadow}/bin/chpasswd -e
    '';
  };

  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "prohibit-password";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      # post-quantum key exchange only
      KexAlgorithms = [
        "mlkem768x25519-sha256"
        "sntrup761x25519-sha512@openssh.com"
      ];
    };
    # The slot module's root keys file (nas's admins), and the keys nas
    # manages per user: Roman's agents, each bound to its source address.
    authorizedKeysFiles = [ "/var/lib/container-slot/managed/authorized_keys.%u" ];
    # Roman's own logins (laptop, KDE/sshfs) use his password, as on nas.
    extraConfig = ''
      Match User roman
        PasswordAuthentication yes
        KbdInteractiveAuthentication yes
    '';
  };
  security.pam.services.sshd.unixAuth = lib.mkForce true;

  # His web file browser (https://daten.roman.bruch-bu.de): nas's nginx
  # does TLS and the login and proxies here; only nas may connect.
  systemd.services.filebrowser = {
    description = "Roman's web file browser";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    serviceConfig = {
      User = "roman";
      Group = "users";
      WorkingDirectory = "/home/roman";
      ExecStart = "${pkgs.filebrowser}/bin/filebrowser --noauth --address 192.168.20.12 --port 8501 --root /home/roman --database /home/roman/filebrowser.db";
      Restart = "always";
      # eth0's static address may come a moment after the unit starts.
      RestartSec = 2;
    };
  };
  networking.firewall.extraCommands = ''
    iptables -A nixos-fw -s 192.168.20.2 -p tcp --dport 8501 -j nixos-fw-accept
  '';

  environment.systemPackages = with pkgs; [
    git
    htop
    rsync
    vim
  ];

  system.stateVersion = "26.11";
}
