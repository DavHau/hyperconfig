# nas's container slots (hyperhermes container-slots, as on som:
# ../som/container-slots.nix): slot data only, every mechanism is a generic
# option there. One slot today, Roman's NixOS (docs/roman-nas-slot.md): his
# ssh logins (his hermes agent on som, his hosted Agave instance, his
# laptop with KDE/sshfs) land in it instead of his plain account on nas.
# The switch is `live` in ./container-slots-data.nix (false: nas as it was,
# plus the slot's host key var).
#
# live = true (booted, never switched live: enp7s0 becomes a port of br0):
# slot `roman` (lan, id 1) on casa's LAN, its root the encrypted dataset
# pool11/enc/slots/roman with his home imported (`slot-storage-import
# roman`), public tcp/22 of nas forwarded to it, his file browser inside
# it behind nas's nginx, his nas account locked.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  d = import ./container-slots-data.nix;
  readVar = p: lib.trim (builtins.readFile "${config.clan.core.settings.directory}/vars/${p}/value");
  gen = config.clan.core.vars.generators;
in
{
  imports = [
    inputs.hyperhermes.nixosModules.container-slots
    ../../modules/nixos/zt-member-api/tokens.nix
    ../../modules/nixos/slot-backup
  ];

  config = lib.mkMerge [
    {
      hyper.ztMemberApiTokens.clients = [ "roman" ];
      # The slot's host key, made before the slot exists so its clients
      # can pin it ahead of the cutover (public half in the repo).
      clan.core.vars.generators.roman-slot-ssh-host = {
        files.ssh_host_ed25519_key = { };
        files."ssh_host_ed25519_key.pub".secret = false;
        runtimeInputs = [ pkgs.openssh ];
        script = ''
          ssh-keygen -q -t ed25519 -N "" -C roman-slot -f "$out"/ssh_host_ed25519_key
        '';
      };
      # The admin token of HA user agave-roman on playa
      # (../../home-assistant/hosts.nix), for Roman's Agave through his slot:
      # `nix run .#home-assistant-apply -- playa` mints it into this var
      # (`clan vars set nas ha-playa-agave-token/token`). A persisted prompt
      # IS the file. A new token restarts the slot at the switch that
      # deploys it (the slot's restartIfChanged below).
      clan.core.vars.generators.ha-playa-agave-token = {
        prompts.token = {
          type = "hidden";
          persist = true;
          description = "HA long-lived access token of user agave-roman on playa, for Roman's container slot on nas";
        };
        files.token.restartUnits = lib.optional d.live "container@roman.service";
      };
      # No user manager of Roman's outlives his sessions (the import's
      # --back writes into his old home as root).
      users.users.roman.linger = false;
    }

    (lib.mkIf d.live {
      services.container-slots = {
        enable = true;
        uplink = "enp7s0";
        uplinkMac = "bc:ee:7b:e0:06:24";
        lanIPv4 = "192.168.20.0/24";
        ipv6Prefix = "fd99:a769:4eae:0";
        # nas's admins (root's keys, infra-space) are the slots' root.
        deployKeys = config.users.users.root.openssh.authorizedKeys.keys ++ [
          (readVar "shared/infra-space-ssh/id_ed25519.pub")
        ];
        # Encrypted like the homes. Scratch sits outside the datasets
        # sanoid snapshots (./automount/snapshots.nix).
        storage = {
          enable = true;
          rootParent = "pool11/enc/slots";
          scratchParent = "pool11/enc/slots-scratch";
        };

        # v4 192.168.20.12 (static in ./slots/roman), v6 fd99:a769:4eae::5107:1.
        slots.roman = {
          id = 1;
          mode = "lan";
          ipv4Address = d.ipv4;
          # once automount has unlocked and mounted pool11/enc
          autoStart = false;
          startedBy = [ "automount.service" ];
          # restarted by a switch that changes its unit or deploys a new
          # ha-playa-agave-token (above): without it nixpkgs' template
          # default (off, no autoStart) makes the switch skip the restart
          restartIfChanged = true;
          # a runaway guard; no MemoryHigh (container-slots header)
          memoryMax = "10G";
          storage = {
            enable = true;
            rootQuota = "2T";
            imports."/home/roman" = {
              source = d.oldHome;
              sourceDataset = "pool11/enc/data";
              uid = 1002;
              gid = 100;
            };
          };
          # his own NixOS from the first start on (./slots/roman): a seed
          # only; his Agave (instance 18) owns the system since 2026-12-07
          # (docs/roman-nas-slot.md), nothing here re-applies it
          initialSystem =
            (pkgs.nixos {
              imports = [
                inputs.hyperhermes.nixosModules.slot
                ./slots/roman/configuration.nix
              ];
            }).toplevel;
          initialConfig = ./slots/roman;
          hostKeyFile = gen.roman-slot-ssh-host.files.ssh_host_ed25519_key.path;
          # his agents' keys, with the restrictions they had on nas
          managedFiles."authorized_keys.roman" = lib.concatLines (
            import ./roman-agent-ssh-keys.nix { inherit config lib; }
          );
          # root in the slot for his hermes agent too, as his Agave has
          # (Dave, D69), with the same restrictions (from som's zt-eu
          # address, no forwarding); the slot's sshd reads
          # authorized_keys.%u here (./slots/roman/configuration.nix, and
          # his Agave fleet's roman machine, which owns the slot's system now)
          managedFiles."authorized_keys.root" = lib.concatLines [
            ''from="${readVar "shared/zerotier-ip-som-zt-eu/ip"}",restrict,pty ${readVar "per-machine/som/hermes-agent-ssh-roman/key.pub"}''
          ];
          credentials.roman-password-hash = gen.nas-user-password-roman.files.user-password-hash.path;
          # his bearer token for edi's zt-eu member API
          # (../../modules/nixos/zt-member-api), for root in the slot only
          credentials.zt-member-api-token = gen.zt-member-api-roman.files.token.path;
          # admin token of HA user agave-roman on playa (above), root only
          credentials.ha-playa-token = gen.ha-playa-agave-token.files.token.path;
          # the casa router forwards tcp/22 of nas.bruch-bu.de to nas
          forwardPorts = [ { port = 22; } ];
          # his file browser, no login of its own: nginx below only
          hostOnlyPorts = [
            {
              port = 8501;
              users = [ "nginx" ];
            }
          ];
        };
      };

      # nas keeps its DHCP lease and DHCPv6 address on the bridge: the IAID
      # its NIC had. nas has no 40-enp7s0 of its own: match the NIC, so
      # 99-ethernet-default-dhcp no longer does.
      systemd.network.networks."40-enp7s0".matchConfig.Name = "enp7s0";
      systemd.network.networks."40-br0" = {
        dhcpV4Config.IAID = 2066873952;
        dhcpV6Config.IAID = 2066873952;
      };

      # automount fails loudly unless the slot's root is mounted, and the
      # bare directory under it stays immutable (./automount).
      encGuard.mounts."/var/lib/nixos-containers/roman" = "pool11/enc/slots/roman";
      services.sanoid.datasets."pool11/enc/slots" = {
        useTemplate = [ "enc" ];
        recursive = true;
      };

      # Roman's account on nas: only the owner of his old files now.
      users.users.roman = {
        hashedPasswordFile = lib.mkForce null;
        hashedPassword = "!";
        shell = lib.mkForce "${pkgs.shadow}/bin/nologin";
        openssh.authorizedKeys.keys = lib.mkForce [ ];
      };
      services.openssh.settings.DenyUsers = [ "roman" ];

      # His file browser runs in the slot; nginx keeps the name, TLS and the
      # basic auth, and his password stays off the LAN.
      systemd.services.filebrowser-roman.enable = false;
      services.nginx.virtualHosts."daten.roman.bruch-bu.de".locations."/" = {
        proxyPass = lib.mkForce "http://${d.ipv4}:8501";
        extraConfig = lib.mkAfter ''
          proxy_set_header Authorization "";
        '';
      };
    })
  ];
}
