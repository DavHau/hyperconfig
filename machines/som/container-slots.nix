# som's container slots (hyperhermes container-slots and slots): the
# project slots, one isolated slot per hermes agent (slotIds, never
# reused), their storage, egress and the slots' vault identities.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
{
  # Container slots for other repos to deploy into (hyperhermes'
  # nixosModules.container-slots, generic). enp6s0 is a port of br0, which
  # keeps its MAC and som's DHCP/SLAAC addresses (networking.publicIPv6,
  # ./exposure.nix). Add one as `slots.<name> = { id; mode; }` (agents: slotIds below; 24: ./stefan-pq.nix).
  # Inbound from the internet needs the slot's v6 allowed on both routers, AIS ZTE first, then Beryl:
  #   router-ais ipv6-rules add --address <v6> --name <slot>
  #   router-cm-beryl -J root@som.d ipv6-rules add --address <v6> --name <slot>
  # router-ais needs the LAN (192.168.1.1, Host header must be that IP):
  # run it on som when away, with ROUTER_AIS_PASSWORD from
  # `clan vars get amy router-ais/password`. `slot-onboard som <slot>`
  # (tools/) prints the handoff for a slot's deployer.
  services.container-slots = {
    enable = true;
    # Root and scratch datasets per slot, for the slots that opt in
    # (slots.<name>.storage.enable; then `slot-storage-migrate <slot>`).
    storage.enable = true;
    uplink = "enp6s0";
    uplinkMac = "a4:0c:66:1b:29:f1";
    lanIPv4 = "192.168.8.0/24";
    ipv6Prefix = "2405:9800:b901:94e3";
    # ../../modules/nixos/ipv4-forward.nix marks the public IPv4's return
    # traffic; the slots' egress mark must stay clear of it.
    foreignMarks.ipv4-forward = config.hyper.ipv4Forward.returnMark;
    # Default root key in the bootstrap system every slot starts with
    # (agent slots take their agent's key instead).
    deployKeys = [ (import ../../modules/nixos/users/agent-keys.nix) ];
    # The borrowed public IPv4 (../../modules/nixos/ipv4-forward.nix, whose
    # return mark also routes the replies of the connections forwarded on
    # into a slot back through the tunnel).
    publicIPv4Interface = "wg-v4fwd";

    # The isolated (agent) slots' own connections leave through Mullvad,
    # like the agents' own traffic (hyper.mullvadEgress, ./egress.nix; 51830 is its
    # table, ../../modules/nixos/mullvad-egress/egress.nix), never the home
    # uplink. No tunnel, no egress. Inbound to the slots is unchanged; som's
    # ../../modules/nixos/vpn.nix sets the loose rpfilter this needs.
    isolatedEgress = {
      interface = "wg-mullvad";
      table = 51830;
    };
    # Their DNS through the same tunnel, to Mullvad's in-tunnel resolver
    # (as ../../modules/nixos/mullvad-egress/dns.nix's unbound asks): never
    # plaintext past som, never som's resolver and its cache shared by
    # every agent. Tunnel down, no DNS either (kill switch). The lan slots
    # ask som's resolved instead (../../modules/nixos/encrypted-dns.nix).
    dns.nameservers = [
      "10.64.0.1"
      "fc00:bbbb:bbbb:bb01::1"
    ];
    # The routers' WAN side, which "never the LAN" does not cover by itself
    # (seen from som, 2026-10-17): the Beryl relays v6 (its addresses are in
    # the LAN /64, its ULA fdea:fc9f:d6a5::1, WAN v4 192.168.1.x), the AIS
    # ZTE is 192.168.1.1 and 2405:9800:b901:94e3:ea81:75ff:fec9:619c on the
    # LAN side, CGNAT 100.67.x on the WAN side: all in the always-dropped
    # ranges. Its WAN v6 is not visible from the LAN; its upstream hop is
    # 2405:9800:b014::1, so that link's /64 is the likely home of it.
    # Through Mullvad these would arrive from the internet anyway.
    isolatedBlockedDestinations = [ "2405:9800:b014::/64" ];

    # v6 2405:9800:b901:94e3::5107:1, v4 from the LAN's DHCP.
    slots.asof = {
      id = 1;
      mode = "lan";
      # services inside reserve memory with MemoryLow=; that
      # only holds if this unit and machine.slice (./configuration.nix)
      # reserve it too.
      memoryLow = "6G";
      # Writes land on bam as slot-asof:vault-parquet-rw, which bam's ACLs
      # admit on /vault/parquet only (../../modules/nixos/vault-ids.nix).
      shares."/vault/parquet" = {
        source = "/vault/parquet";
        user = "slot-asof";
      };
    };

    # The mm project. v6 2405:9800:b901:94e3::5107:2, v4 from the LAN's DHCP.
    slots.mm = {
      id = 2;
      mode = "lan";
      # Writes land on bam as slot-mm:vault-parquet-rw, as for asof.
      shares."/vault/parquet" = {
        source = "/vault/parquet";
        user = "slot-mm";
      };
    };

    # Agents working on asof; root takes the agent@amy key above.
    # v6 2405:9800:b901:94e3::5107:3, v4 from the LAN's DHCP.
    slots.asof-agents = {
      id = 3;
      mode = "lan";
      # The nmm agents' TeamClaude client key (generator below), as the
      # guest's system credential teamclaude-key: the service running
      # their omp takes it with LoadCredential = "teamclaude-key", so the
      # key is never copied in by hand.
      credentials.teamclaude-key = config.clan.core.vars.generators.teamclaude-nmm.files.key.path;
    };
  };

  # The asof-agents slot (nmm's `agents` machine, deployed from its own
  # flake) gets its own gateway client, so it can be revoked or rotated
  # alone. No restartUnits: restarting the slot would end the swarm's
  # sessions, so a rotated key reaches the slot at its next restart of
  # container@asof-agents. The `sk-ant-oat01-` prefix is load-bearing, as
  # for every gateway key (../../modules/nixos/provider-keys.nix): omp
  # presents as Claude Code only when its key looks like a subscription
  # token.
  hyper.teamclaudeGateway.clientKeys.nmm = "teamclaude-nmm";
  clan.core.vars.generators.teamclaude-nmm = {
    runtimeInputs = [ pkgs.openssl ];
    script = ''
      printf 'sk-ant-oat01-%s' "$(openssl rand -hex 32)" > "$out/key"
    '';
    files.key.secret = true;
  };

  # Slots move onto their datasets one at a time: opt in, deploy, then
  # `slot-storage-migrate <slot>` (hyperhermes container-slots-storage).
  services.container-slots.slots = {
    # The agent slots.
    dave-hermes.storage.enable = true;
    adam.storage.enable = true;
    b3x.storage.enable = true;
    chris.storage.enable = true;
    domi.storage.enable = true;
    egg.storage.enable = true;
    j.storage.enable = true;
    momentum.storage.enable = true;
    pinpox.storage.enable = true;
    rti.storage.enable = true;
    stefan.storage.enable = true;
    willi.storage.enable = true;
    thaiger.storage.enable = true;
    mm.storage.enable = true;
    # ~38G stays backed up (workspaces, notes-cache, nmm, ...); the
    # agent's ~/.cache (sccache, rust targets, ~22G) goes to scratch.
    asof-agents.storage = {
      enable = true;
      rootQuota = "60G";
      scratchPaths."/home/agent/.cache" = {
        uid = 1000;
        gid = 993;
        mode = "0755";
      };
    };
    # The slot's data stays backed up; only caches go to scratch.
    asof.storage = {
      enable = true;
      rootQuota = "150G";
      scratchQuota = "100G";
    };
  };

  # One isolated slot per hermes agent (hyperhermes' slots module), off
  # until the agent starts it. The ids are fixed: addresses, ports and the
  # router rules derive from them, so never renumber or reuse one; a new
  # agent takes the next free id. The deploy key is the agent's own clan
  # key (hermes-agent-ssh-<name>, hyperhermes.nixosModules.clan), the one
  # vit's GPU accounts also trust. Hostname slot.<agent>.davhau.fyi, on the
  # agents' site (public exposure, records in exposure.dnsRecords, ./exposure.nix);
  # the old <agent>.slots.davhau.com only redirects there during the
  # transition. The other container slots above have no public hostname,
  # so nothing of theirs moves.
  services.hyperhermes.agents =
    let
      slotIds = {
        dave-hermes = 4;
        adam = 5;
        chris = 6;
        domi = 7;
        egg = 8;
        j = 9;
        momentum = 10;
        pinpox = 11;
        rti = 12;
        stefan = 13;
        willi = 14;
        b3x = 15;
        joe = 16;
        thaigersprint = 17;
        # 18: retired (was bumper, removed); never reuse.
        roman = 19;
        daniel = 20;
        daniel-meli = 21;
        voice = 22;
        fpv = 23;
        # 24: ./stefan-pq.nix (services.container-slots), not an agent.
        janine = 25;
        wolfgang = 26;
        anke = 27;
        davhau-bot = 28;
        wiwo = 29;
      };
      # Container names are capped at 11 chars (nspawn veth names,
      # hyperhermes container-slots); longer agent names get a short one
      # here. Their hostname stays slot.<agent>.davhau.fyi. Never rename:
      # a new name is a new, empty slot.
      slotNames = {
        thaigersprint = "thaiger";
      };
      # Public names of a slot's owner, routed into the slot on the shared
      # IPv4 like slot.<agent>.davhau.fyi (80 to its vhost, 443 by SNI). Their
      # DNS is the owner's: A at the public IPv4, AAAA at the slot's v6.
      slotHostnames = {
        thaigersprint = [
          "thaigersprint.org"
          "www.thaigersprint.org"
        ];
      };
    in
    # The agents with `slot` (./hermes-agents-data.nix); the others keep
    # their id above, reserved, so turning `slot` back on finds their state.
    lib.mapAttrs (name: _: {
      slot = {
        enable = true;
        id =
          slotIds.${name} or (throw "machines/som: hermes agent ${name} has no slot id; add it to slotIds");
        extraHostnames = slotHostnames.${name} or [ ];
      }
      // lib.optionalAttrs (slotNames ? ${name}) { name = slotNames.${name}; };
    }) (lib.filterAttrs (_: a: a.slot) (import ./hermes-agents-data.nix));
  services.hyperhermes.slots = {
    legacyDomain = "slots.davhau.com";
    egress = "Mullvad (its outbound address is a Mullvad one, not its own IPv6 or the public IPv4)";
  };

  users.users.slot-asof = {
    isSystemUser = true;
    uid = 1201;
    group = "vault-parquet-rw";
    description = "asof container slot's identity on /vault/parquet";
  };
  users.users.slot-mm = {
    isSystemUser = true;
    uid = 1202;
    group = "vault-parquet-rw";
    description = "mm container slot's identity on /vault/parquet";
  };
}
