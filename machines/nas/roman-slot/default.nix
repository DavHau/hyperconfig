# Roman's NixOS container slot on nas: his ssh logins (his hermes agent on
# som, his hosted Agave instance, his laptop with KDE/sshfs) land in a
# container slot that is his own NixOS (he is root there and installs what
# he wants), instead of a plain account on nas. Plan, cutover, rollback:
# docs/roman-nas-slot.md. The switch is `live` in ./data.nix.
#
# Always (live or not, nothing of it runs by itself):
#   - clan var roman-slot-ssh-host: the slot's ssh host key, made before
#     the slot exists so clients can pin it ahead of the cutover;
#   - `roman-slot preseed|cutover|back|status` (./roman-slot.sh): copies
#     Roman's home into the slot's dataset and seeds its system while
#     everything still runs on nas (repeatable), the cutover and back.
#
# live = true (deployed with switch-to-configuration boot and a reboot:
# enp7s0 becomes a port of the bridge br0):
#   - container slot `roman` (hyperhermes container-slots, lan mode, id 1)
#     on casa's LAN at 192.168.20.12 / fd99:a769:4eae::5107:1; its root is
#     the dataset pool11/enc/slots/roman (encrypted, below pool11/enc), so
#     the slot starts only once automount has unlocked and mounted it
#     (encGuard, ../automount);
#   - ssh from outside (the casa router's port forward of tcp/22 to nas)
#     goes to the slot: DNAT of tcp/22 arriving for nas from non-private
#     sources (Agave's egress, the casa hairpin 91.2.31.97, the internet);
#     admins reach nas over the meshes as before;
#   - Roman's account on nas is locked (no password, no keys, DenyUsers);
#     his web file browser runs in the slot (nginx and its basic auth stay
#     here, proxying to it);
#   - his agents' keys and his password move into the slot (managed file,
#     credential), with the same restrictions as before.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  d = import ./data.nix;
  live = d.live;
  readVar = p: lib.trim (builtins.readFile "${config.clan.core.settings.directory}/vars/${p}/value");
  gen = config.clan.core.vars.generators;
  zfs = config.boot.zfs.package;

  # The slot's system as first seeded (Roman's from then on).
  guestSystem =
    (pkgs.nixos {
      imports = [
        inputs.hyperhermes.nixosModules.slot
        ./guest/configuration.nix
      ];
    }).toplevel;

  # Same keys and restrictions as on nas's account before
  # (../roman-agent-ssh.nix): his hermes agent on som from som's zt-eu
  # address, his hosted Agave instance from its egress address.
  agentKeys = import ../roman-agent-ssh-keys.nix { inherit config lib; };

  tools = pkgs.writeShellApplication {
    name = "roman-slot";
    runtimeInputs = [
      zfs
      pkgs.coreutils
      pkgs.findutils
      pkgs.util-linux
      pkgs.rsync
      pkgs.gnugrep
      pkgs.procps
      pkgs.iproute2
      config.systemd.package
      config.nix.package
    ];
    text = ''
      ROOT_DATASET=${lib.escapeShellArg d.rootDataset}
      ROOT=${lib.escapeShellArg d.root}
      HOME_IN_SLOT=${lib.escapeShellArg d.home}
      OLD_HOME=${lib.escapeShellArg d.oldHome}
      GUEST_SYSTEM=${guestSystem}
      GUEST_SRC=${./guest}
      LIVE=${lib.boolToString live}
      ${builtins.readFile ./roman-slot.sh}
    '';
  };
in
{
  imports = [ inputs.hyperhermes.nixosModules.container-slots ];

  config = lib.mkMerge [
    {
      # The slot's host key; public half in the repo for the clients' pins.
      clan.core.vars.generators.roman-slot-ssh-host = {
        files.ssh_host_ed25519_key = { };
        files."ssh_host_ed25519_key.pub".secret = false;
        runtimeInputs = [ pkgs.openssh ];
        script = ''
          ssh-keygen -q -t ed25519 -N "" -C roman-slot -f "$out"/ssh_host_ed25519_key
        '';
      };
      environment.systemPackages = [ tools ];
      # No user manager of Roman's outlives his sessions: `roman-slot back`
      # writes into his old home as root (it also refuses while any of his
      # processes run).
      users.users.roman.linger = false;
    }

    (lib.mkIf live {
      services.container-slots = {
        enable = true;
        uplink = "enp7s0";
        uplinkMac = "bc:ee:7b:e0:06:24";
        lanIPv4 = "192.168.20.0/24";
        ipv6Prefix = "fd99:a769:4eae:0";
        # nas's admins (root's keys, infra-space) are the slot's root.
        deployKeys = config.users.users.root.openssh.authorizedKeys.keys ++ [
          (readVar "shared/infra-space-ssh/id_ed25519.pub")
        ];
        slots.roman = {
          id = 1;
          mode = "lan";
          # started by automount once the dataset is mounted (encGuard below)
          autoStart = false;
          memoryHigh = "6G";
          memoryMax = "8G";
          hostKeyFile = gen.roman-slot-ssh-host.files.ssh_host_ed25519_key.path;
          managedFiles."authorized_keys.roman" = lib.concatLines agentKeys;
          credentials.roman-password-hash = gen.nas-user-password-roman.files.user-password-hash.path;
        };
      };

      # nas keeps its DHCP lease and DHCPv6 address on the bridge: the IAID
      # its NIC had (networkd derives it from the interface name otherwise).
      # nas has no 40-enp7s0 of its own (container-slots forces only its
      # networkConfig): match the NIC, so 99-ethernet-default-dhcp no longer does.
      systemd.network.networks."40-enp7s0".matchConfig.Name = "enp7s0";
      systemd.network.networks."40-br0" = {
        dhcpV4Config.IAID = 2066873952;
        dhcpV6Config.IAID = 2066873952;
      };
      # Forwarding the slot's replies out the port they came in on is
      # intended; no redirects to the slot.
      boot.kernel.sysctl."net.ipv4.conf.br0.send_redirects" = 0;
      boot.kernel.sysctl."net.ipv4.conf.all.send_redirects" = 0;
      # Bridged frames (the LAN to the slot over br0) go through iptables'
      # FORWARD, so roman-slot-fwd below applies to them too; pinned, not
      # left to br_netfilter's default. FORWARD's policy stays ACCEPT (the
      # NixOS firewall filters INPUT only): roman-slot-fwd's REJECT is the
      # rule, not a policy.
      boot.kernelModules = [ "br_netfilter" ];
      boot.kernel.sysctl."net.bridge.bridge-nf-call-iptables" = 1;
      boot.kernel.sysctl."net.bridge.bridge-nf-call-ip6tables" = 1;

      # The slot's root is an encrypted dataset: nothing starts it, or
      # writes below its mountpoint, unless that dataset is mounted.
      encGuard.mounts.${d.root} = d.rootDataset;
      encGuard.services."container@roman" = [ d.root ];
      # Not before `roman-slot cutover` has made the final copy of his home
      # (else the slot would start at the cutover's boot on a stale copy).
      systemd.services."container@roman".unitConfig.ConditionPathExists = "/var/lib/roman-slot/cutover-done";

      # Snapshots like his home had (pool11/enc/data: template enc).
      services.sanoid.datasets.${d.rootDataset}.useTemplate = [ "enc" ];

      # tcp/22 for nas from outside the private ranges -> the slot.
      networking.firewall.extraCommands = ''
        iptables -t nat -N roman-slot 2>/dev/null || true
        iptables -t nat -F roman-slot
        iptables -t nat -C PREROUTING -j roman-slot 2>/dev/null || iptables -t nat -I PREROUTING 1 -j roman-slot
        for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 127.0.0.0/8; do
          iptables -t nat -A roman-slot -s "$net" -j RETURN
        done
        iptables -t nat -A roman-slot -i br0 -d 192.168.20.2 -p tcp --dport 22 -j DNAT --to-destination ${d.ipv4}:22
        # The slot's file browser (no login of its own) only for nas's
        # nginx: nas forwards and masquerades wg-casa, so a forwarded
        # connection would look like nas to the slot's firewall.
        iptables -N roman-slot-fwd 2>/dev/null || true
        iptables -F roman-slot-fwd
        iptables -C FORWARD -j roman-slot-fwd 2>/dev/null || iptables -I FORWARD 1 -j roman-slot-fwd
        iptables -A roman-slot-fwd -d ${d.ipv4} -p tcp --dport 8501 -j REJECT --reject-with tcp-reset
        iptables -N roman-slot-out 2>/dev/null || true
        iptables -F roman-slot-out
        iptables -C OUTPUT -j roman-slot-out 2>/dev/null || iptables -I OUTPUT 1 -j roman-slot-out
        iptables -A roman-slot-out -d ${d.ipv4} -p tcp --dport 8501 -m owner ! --uid-owner nginx -j REJECT --reject-with tcp-reset
      '';
      networking.firewall.extraStopCommands = ''
        iptables -t nat -D PREROUTING -j roman-slot 2>/dev/null || true
        iptables -t nat -F roman-slot 2>/dev/null || true
        iptables -t nat -X roman-slot 2>/dev/null || true
        iptables -D FORWARD -j roman-slot-fwd 2>/dev/null || true
        iptables -F roman-slot-fwd 2>/dev/null || true
        iptables -X roman-slot-fwd 2>/dev/null || true
        iptables -D OUTPUT -j roman-slot-out 2>/dev/null || true
        iptables -F roman-slot-out 2>/dev/null || true
        iptables -X roman-slot-out 2>/dev/null || true
      '';

      # Roman's account on nas: only the owner of his files now.
      users.users.roman = {
        hashedPasswordFile = lib.mkForce null;
        hashedPassword = "!";
        shell = lib.mkForce "${pkgs.shadow}/bin/nologin";
        openssh.authorizedKeys.keys = lib.mkForce [ ];
      };
      services.openssh.settings.DenyUsers = [ "roman" ];

      # His web file browser runs in the slot now (as roman, on his home,
      # ./guest/configuration.nix); nginx here keeps the name, TLS and the
      # basic auth and proxies to it. Nothing on this host reads the
      # slot's tree as a user (a link the slot plants would be followed).
      systemd.services.filebrowser-roman.enable = false;
      services.nginx.virtualHosts."daten.roman.bruch-bu.de".locations."/".proxyPass =
        lib.mkForce "http://${d.ipv4}:8501";
      # The slot's file browser has no login; his password (also his ssh
      # and sudo password there) does not need to cross the LAN.
      services.nginx.virtualHosts."daten.roman.bruch-bu.de".locations."/".extraConfig = lib.mkAfter ''
        proxy_set_header Authorization "";
      '';

      # The slots' roots: root's only. A slot root's setuid-root file is
      # setuid-root on this host's disk (idmapped ownership): no host user
      # may ever reach into a root tree.
      systemd.tmpfiles.rules = [ "d /var/lib/nixos-containers 0700 root root -" ];
    })
  ];
}
