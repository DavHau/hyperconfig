# Container slots: NixOS containers that behave like small VMs owned by
# another repo. This host declares only the shell of each slot (network,
# limits, isolation); what runs inside is whatever system the slot's
# deployer last switched to. Nothing here ever rewrites a slot's system.
# Generic, not tied to hermes: `services.container-slots`. The agents' own
# slots (./slots) are slots of this module.
#
# Deploying into a slot, from the other repo (builds run on this host's
# nix-daemon through the slot, so nothing unsigned has to be pushed; only
# .drv files, which are content-addressed, are copied):
#
#   nixos-rebuild switch --flake .#<cfg> \
#     --target-host root@<slot> --build-host root@<slot>
#
# An IPv6 <slot> goes in brackets, root@[<v6>]; nixos-rebuild strips them for
# ssh. A bare IPv6 literal fails in nix-copy-closure ("invalid URL
# authority").
#
# The guest config imports nixosModules.slot (./slot; hyperconfig's flake
# exports it as well): `boot.isNspawnContainer = true;` (what
# nixos-generate-config emits inside nspawn), sshd with the host-provided
# authorized_keys (see first boot below) and host key. The guest must keep
# its own way in (sshd + a key for root): this host does not repair a slot
# that locked its deployer out.
#
# What the host provides, so the guest config does not have to:
#   - addresses: the slot's public v6 /128 (<ipv6Prefix>::5107:<id hex>) is
#     set on eth0 before the guest's init runs; isolated slots also get
#     10.43.<id>.2 and default routes via this host. lan slots take v4 from
#     the LAN's DHCP (NixOS's default dhcpcd does that) and their v6 default
#     route from the router's RAs; their MAC is fixed (02:43:51:07:00:<id>)
#     so the DHCP lease is stable.
#   - DNS: a resolv.conf is copied in at every start, from `dns`. The
#     host's own resolv.conf points at resolved's loopback stub, which no
#     slot can reach. By default every slot gets public resolvers (Quad9).
#     Isolated and lan slots are configured apart because they reach
#     different things:
#       isolated  `dns.nameservers`, reached the way the slot's own traffic
#                 leaves. isolated-out lets port 53 through to exactly these
#                 addresses even inside the always-dropped private ranges,
#                 so a VPN's in-tunnel resolver behind `isolatedEgress`
#                 works (e.g. Mullvad's 10.64.0.1). Never a resolver on this
#                 host: isolated slots must not reach the host, and one
#                 shared caching resolver would let one slot learn what
#                 another looked up.
#       lan       `dns.nameservers` too, or with `dns.lanHostResolver` this
#                 host's resolver at `dns.hostResolverAddress`
#                 (<ipv6Prefix>::5107:0; slot ids start at 1). The address
#                 is put on the bridge, deprecated so the host never sends
#                 from it, and its port 53 is opened to the lan slots' MACs
#                 only. The address is in the slots' on-link /64, so it needs
#                 no route. Not a link-local address: resolved's
#                 DNSStubListenerExtra= drops the scope, and the kernel
#                 refuses to bind an unscoped link-local address. The
#                 deployment runs the resolver there.
#   - first boot: a bootstrap system (sshd) seeds the slot's profile if it
#     has none yet. After that the profile belongs to the deployer. Its sshd
#     lets in root with the slot's `deployKeys` (default: the host-wide
#     list) and the keys in its `deployKeyFiles` (runtime files, read
#     then; each must be a regular file owned by root, read without
#     following a link), from a file this host bind-mounts read-only at
#     /var/lib/container-slot/authorized_keys at every start. The keys live
#     in that file, not in the bootstrap system, so one bootstrap serves
#     slots with different deployers. The file is owned by the slot's root
#     (sshd's StrictModes refuses a file owned by anyone else, and a host
#     root file shows up as nobody in the slot's user namespace); the
#     read-only bind keeps the slot from rewriting it. It sits under /var,
#     not /etc, so it survives a guest whose /etc is an overlay.
#   - host key: one ed25519 key per slot, generated here once
#     (/var/lib/container-slots/host-keys/<slot>/) and bind-mounted
#     read-only at /var/lib/container-slot/ssh_host_ed25519_key the same
#     way, so it survives resets, hard resets and redeploys, and this host
#     can pin it: known_hosts next to it lists the slot's addresses
#     (`hostKeysDir`). The bootstrap's sshd uses it; a deployed guest
#     keeps it through nixosModules.slot (`services.openssh.hostKeys`,
#     mkDefault), or clients that pin it refuse the slot.
#   - root keys in a deployed guest: a guest whose own sshd config does not
#     read the file above still gets the slot's `rootKeys` (unless null):
#     container-slot-<slot>-root-keys.service, after every start of the
#     slot and every change of the list, runs a store script inside the
#     running slot as the slot's own root (systemd-run -M: no more rights
#     than that root, so a link the guest plants only misleads the guest)
#     that rewrites one marked block of /root/.ssh/authorized_keys. The
#     rest of the file and the guest stay untouched; `[ ]` empties the block
#     (revocation; null leaves it as it was). No slot restart. The guest's root can drop the block; it
#     comes back at the next slot start or list change.
#   - managed files: `managedFiles.<name> = "<content>"` keeps public files
#     (allowlists, hashes; the content is in the store, never a secret) at
#     /var/lib/container-slot/managed/<name> in the running guest, mode
#     0444, rewritten the same way as root keys
#     (container-slot-<slot>-files.service, as the slot's own root, after
#     every start and every change); files there that are no longer listed
#     are removed. No slot restart; a guest service that reads one picks up
#     a change by re-reading it.
#   - published binaries: `publishBins = [ "<bin>" ]` makes the slot's
#     current system's /run/current-system/sw/bin/<bin> available to this
#     host's users as /run/container-slot-bins/<slot>/<bin>, a link into
#     the store. Host root resolves it (container-slot-<slot>-bins.service,
#     at every switch and whenever the slot's system profile changes) and
#     takes only a target of the form /nix/store/<hash>-<name>/bin/<bin>,
#     a regular file. The binary is the slot's code: whoever runs it here
#     runs the slot's code with their own rights, so wrap it in a sandbox.
#   - start: `autoStart` (default on) starts the slot at boot; off, the
#     unit container@<slot> exists and something else starts it
#     (./slots).
#   - the root tree: the slot's root owns /var/lib/nixos-containers/<slot>
#     (user namespace, ownership auto), but nixpkgs' container start script
#     runs as host root on it (mkdir -p, chmod, touch, cp) and follows
#     symlinks. A slot that replaced /root by a link to / would get host
#     root to chmod 0700 this host's /. So before every start, with the
#     slot stopped (nothing of it runs to race the check), the prep step
#     refuses to start a slot whose usr, usr/bin, etc, var, var/lib,
#     var/lib/private or root is a symlink (checked top-down, so each
#     check resolves no planted link), and removes a symlinked
#     etc/resolv.conf (replaced by the copy anyway) and any symlinked
#     etc/machine-id: the script touches it unless it exists, and whether
#     a link's target exists is host state the agent can flip between the
#     check and the touch (a second hop in its own home). etc/os-release
#     stays: a NixOS guest's is always a link, and the script already
#     leaves a link alone. nixpkgs upstream has no fix (checked 2026-10).
#
# Evaluation cost: this host evaluates no NixOS system per slot. All slots
# share one bootstrap system (no keys of its own, see first boot; nspawn
# sets the hostname to the slot name), and the containers module's
# per-container `config` stays undefined, so its eval-config is never
# forced.
#
# Isolation: every slot runs in its own user namespace, at a fixed host uid
# base (uidBase: 0x60000000 + id * 0x10000; container uid n is host uid
# base + n), so its root is an unprivileged uid here and an untrusted user of
# this host's nix-daemon (sandboxed builds, cache substitution; no unsigned
# imports, no settings). It still reads the whole host /nix/store and shares
# the host kernel; its builds run in nix-daemon's cgroup, outside memoryMax.
#
# Memory limits never stall the host. A cgroup at its MemoryHigh= is
# throttled: its own tasks reclaim (swap, zswap compression) in a loop for
# as long as it keeps allocating, even with the host's RAM free; with idle
# cores no CPU weight bounds that reclaim, and none helps with the shared
# LRU/zswap locks (a slot's job slice at its MemoryHigh burned 25 of 32
# cores in system time and stalled the host).
# So: no MemoryHigh (no option for it); memoryMax is only a runaway guard
# well above the normal peak; systemd-oomd kills the most reclaiming leaf
# cgroup of a slot stalled on memory (pressureKill, default 50 % for 20 s:
# a job at its memoryMax with swap allowed reclaims as long as swap takes
# pages, as stuck as at a MemoryHigh, so the kill carries both);
# CPU is shared by weight (cpuWeight, default 50, below the 100 of the
# other containers in machine.slice), never
# capped, so idle cores stay usable. oomd cannot see a guest's
# ManagedOOMPreference (the guest's cgroups are owned by its uid): a guest
# keeps its essentials out of the pick with MemoryLow= (reclaim, and so
# oomd's ranking, skips protected memory) and its job slice's MemoryMax
# well below the slot's memoryMax. Inside a slot the same holds for the
# project's own slices: no MemoryHigh, MemoryMax as a cap, swap allowed,
# OOMPolicy=kill on job units, ManagedOOMMemoryPressure=kill on the job
# slice. MemorySwapMax is a fair share, never 0: 0 also stops the host's
# own reclaim from swapping the cgroup, pinning its idle pages in RAM.
#
# Shares: `shares.<path in slot> = { source; user; }` serves a host directory
# into the slot through bindfs running as host account `user`. Every
# operation reaches `source` as that account, so its uid/gids alone decide
# what the slot may do there (for NFS sec=sys: what the server grants those
# ids). The slot sees the tree owned by its root and a+rwX, so any slot user
# can try anything and the host-side identity says yes or no; chown/chgrp are
# ignored. The kernel resolves symlinks inside the slot, but bindfs itself
# works by path, so a racing slot could steer an operation through a symlink
# it swaps in: give `user` rights on `source` only, never broader groups.
# `readOnly = true` mounts the share read-only twice over (bindfs `-o ro`
# and a read-only bind into the slot), on top of whatever `user` may do.
#
# Shares come and go without the slot noticing more than an empty directory
# meanwhile: the slot never waits for them (a share's NFS server down at
# boot does not keep the slot down), and they reach it by mount
# propagation, not by the bind taken at slot start. The slot binds the
# (still empty) share directory
# under /run/container-slots/<slot> at start; each share unit mounts bindfs
# there afterwards (ordered after the slot). /run is a shared mount
# (systemd's default), and the slot's bind of a directory inside it is a
# slave of that peer group, so every later (re)mount there propagates into
# the running slot. A share retries forever, also when the mount its source
# is on failed (upheldBy: Restart= does not cover a unit that never started
# for a failed dependency); a hung NFS source only stalls I/O until its
# server is back. Mount such a source directly below a local directory: an
# NFS mount inside another one keeps every sandboxed unit of the host from
# starting while the server is down.
#
# Credentials: `credentials.<id> = "<host path>"` hands a host secret file
# to the slot as a systemd system credential (nspawn's
# --load-credential=<id>:<path>), so a secret reaches the guest without
# being copied in by hand or sitting in the store. The guest finds it at
# /run/credentials/@system/<id>, readable by its root only; a guest service
# takes it with `serviceConfig.LoadCredential = "<id>";` (no path: from the
# system credentials) as $CREDENTIALS_DIRECTORY/<id>, or with
# `ImportCredential = "<id>";`. nspawn reads the file when the slot starts:
# a changed file reaches the guest at the next restart of container@<slot>,
# and a missing one keeps the slot from starting. A clan var's
# `restartUnits = [ "container@<slot>.service" ]` makes that restart happen
# at the switch that deploys the new value only where the unit has
# restartIfChanged (`autoStart` slots; others set `restartIfChanged = true`).
#
# Modes (host-side only; the guest cannot tell and need not care):
#   isolated  routed veth; this host answers NDP on the bridge for the /128
#             and forwards. The slot reaches the internet only (v4 NAT'd);
#             LAN, private ranges, `isolatedBlockedDestinations`, other
#             slots and this host itself are dropped; inbound is open to the
#             /128 (the guest's firewall decides). v4 inbound only on
#             `publicIPv4Ports`: TCP arriving on `publicIPv4Interface` (the
#             link a public IPv4 arrives on) at one of those ports is DNATed
#             to the same port at 10.43.<id>.2, client address kept. With
#             `isolatedEgress`, every connection the slot opens leaves
#             through that interface (e.g. a VPN tunnel), masqueraded to
#             its addresses, v6 included; connections that came in (v6
#             from the internet, forwarded v4) answer the way they came. A
#             forward-chain kill switch drops the slot's own connections on
#             any other interface, so a dead tunnel means no egress, not the
#             home uplink. It needs a loose reverse-path filter (asserted).
#             `allowTo = [ { address; ports; } ]` opens exactly those v6
#             addresses and TCP ports (e.g. one API of a lan slot), from
#             the slot's own v6, out through the bridge, unmarked (never
#             through `isolatedEgress`) and unmasqueraded: the server sees
#             the slot's address. Nothing else of the LAN opens.
#             While a slot is stopped, unreachable routes for 10.43.0.0/16
#             and its /128 keep its addresses from falling back to the LAN
#             (where any peer could claim the v6 by NDP). The veth's host
#             side fd43:5107::<id>:1 (the slot's v6 gateway) is deprecated,
#             so this host's own connections to the /128 come from its
#             uplink address, not from the gateway.
#   lan       veth on the LAN bridge: a LAN peer like any other, unfiltered.
#             With `dns.lanHostResolver` it also reaches port 53 on this
#             host's resolver address.
# Either way inbound from the internet may additionally need an allow rule
# for the slot's v6 address on the routers in front of the LAN (the
# deployment's business).
#
# Enabling this turns the uplink NIC into a port of the bridge; the bridge
# keeps the NIC's MAC and takes over its DHCP/RA config.
#
# Storage: with `storage.enable` and a slot's `storage.enable`, the slot's
# root is a ZFS dataset (backed up, refquota) and its churn (/scratch,
# /var/tmp, /var/cache, docker/podman state, root's ~/.cache, more per
# slot) lives on a second, unsnapshotted one (./container-slots-storage).
# There too: `storage.required` (never start on a plain directory, e.g.
# while an encrypted parent is locked) and `storage.imports` (move an
# existing host directory, e.g. a user's home, into the slot:
# `slot-storage-import`).
#
# Starting with another unit: `startedBy = [ "<unit>" ]` orders the slot
# (and its storage unit) after those units and starts it with them, e.g.
# the unit that unlocks and mounts an encrypted pool (with autoStart off).
#
# First system: `initialSystem` (a NixOS toplevel built from the slot's own
# config) seeds the slot instead of the bootstrap, and `initialConfig` (a
# directory) becomes its /etc/nixos, both only while the slot has no
# system yet. From then on both are the slot's own.
#
# Ports of a lan slot with a static v4 (`ipv4Address`, set by its guest):
#   - `forwardPorts`: TCP for this host's own addresses on the bridge,
#     arriving there from outside the private ranges (the router's port forward,
#     i.e. the internet) is DNATed to the slot; the private ranges (LAN,
#     meshes) still reach this host. The slot must route its v4 replies
#     through this host (its default gateway), so they are translated back.
#   - `hostOnlyPorts`: ports of the slot only the named users of this host
#     (or none) may connect to (e.g. a reverse proxy in front of a service without a
#     login of its own): this host's other users are rejected (output), and
#     so is every forwarded or bridged connection (br_netfilter is loaded
#     and the bridge-nf-call sysctls pinned to 1, so bridged LAN frames pass
#     the forward hook too).
# Both live in nft table `inet container-slots-ports`: in
# networking.nftables when the host uses it, else loaded by
# container-slots-ports.service next to an iptables firewall.
#
# The slots' roots: /var/lib/nixos-containers is root's only (0700). With
# idmapped ownership a slot's setuid-root file is setuid-root on this
# host's disk, so no host user may ever reach into a root tree.
#
# Rescue (admin only): reseed a slot with its bootstrap system:
#   rm /nix/var/nix/profiles/per-container/<slot>/system
#   systemctl restart container@<slot>
# (agent slots: `systemctl start agent-slot-reset@<slot>`, ./slots)
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (import ../lib/core.nix { inherit lib; }) watchedPath;
  cfg = config.services.container-slots;
  inherit (lib) mkOption types;

  hex = id: lib.toLower (lib.toHexString id);
  hex2 = id: lib.fixedWidthString 2 "0" (hex id);
  ipv6Of = slot: "${cfg.ipv6Prefix}::5107:${hex slot.id}";
  # The host side of an isolated slot's veth: the slot's v6 gateway.
  # ./slots refuses other agents' packets from fd43:5107::/64.
  hostIPv6Of = slot: "fd43:5107::${hex slot.id}:1";

  isolated = lib.filterAttrs (_: s: s.mode == "isolated") cfg.slots;
  lanSlots = lib.filterAttrs (_: s: s.mode == "lan") cfg.slots;
  lanMacOf = slot: "02:43:51:07:00:${hex2 slot.id}";
  # The host's resolver address for the lan slots (see DNS above): <id> 0,
  # which no slot can have.
  hostResolverAddress = "${cfg.ipv6Prefix}::5107:0";
  useHostResolver = cfg.dns.lanHostResolver && lanSlots != { };
  # nspawn names the host side of the veth ve-<name> (routed) or vb-<name>
  # (bridged); the rules below match those names.
  vethOf = name: "ve-${name}";
  isolatedIfs = lib.concatMapStringsSep ", " (n: ''"${vethOf n}"'') (lib.attrNames isolated);
  forwarded = lib.filterAttrs (_: s: s.publicIPv4Ports != [ ]) isolated;
  ports = slot: lib.concatMapStringsSep ", " toString slot.publicIPv4Ports;
  isolatedV6s = lib.concatMapStringsSep ", " ipv6Of (lib.attrValues isolated);
  # allowTo (see the module header): one rule per isolated slot and
  # address, ending in `verdict`.
  allowToRules =
    verdict:
    lib.concatStrings (
      lib.mapAttrsToList (
        name: slot:
        lib.concatMapStrings (a: ''
          iifname "${vethOf name}" ip6 saddr ${ipv6Of slot} ip6 daddr ${a.address} tcp dport { ${
            lib.concatMapStringsSep ", " toString a.ports
          } } ${verdict}
        '') slot.allowTo
      ) isolated
    );

  egress = cfg.isolatedEgress;
  # Where an isolated slot's own connections may leave: the egress
  # interface if there is one, else the bridge (the home uplink).
  outIf = if egress != null then egress.interface else cfg.bridge;
  # fwmark of the packets of connections an isolated slot opened, which the
  # egress rule routes into egress.table. 0x02000000: outside every other
  # mark on the host (checked by an assertion below): the Mullvad app's
  # 0x6d6f6c65, tailscale's 0xff0000 mask and `foreignMarks`. Decimal,
  # which networkd and nft read.
  egressMark = 33554432;
  otherMarks = {
    mullvad-app = 1836018789;
    tailscale = 16711680;
  }
  // cfg.foreignMarks;
  # ", "-prefixed, appended to the always-dropped ranges in isolated-out
  blockedOf = ds: lib.concatMapStrings (d: ", ${d}") ds;
  blocked4 = blockedOf (lib.filter (d: !lib.hasInfix ":" d) cfg.isolatedBlockedDestinations);
  blocked6 = blockedOf (lib.filter (lib.hasInfix ":") cfg.isolatedBlockedDestinations);
  # The slot's own route metrics stay below this, so the unreachable routes
  # only answer while the slot (and its routes) is gone.
  failClosedMetric = 65535;

  profileDir = name: "/nix/var/nix/profiles/per-container/${name}";

  # Mounted read-only over the slot's /nix/var/nix. Nix's "auto" store
  # picks the local store whenever that directory is writable, which for
  # root in a slot it is (it lives in the container's own root), and then
  # fails remounting the shared store; environment.variables.NIX_REMOTE
  # does not reach `env -i` commands such as nixos-rebuild's --build-host
  # builds. Read-only, "auto" means the daemon. The module's own binds
  # (db, daemon-socket, profiles, gcroots) land on top; their mount points
  # must already exist here.
  nixStateStub = "/var/lib/container-slots/nix-var";

  resolvConfOf =
    nameservers:
    pkgs.writeText "container-slot-resolv.conf" (
      lib.concatMapStrings (ns: "nameserver ${ns}\n") nameservers
    );
  resolvConf = resolvConfOf cfg.dns.nameservers;
  lanResolvConf = if cfg.dns.lanHostResolver then resolvConfOf [ hostResolverAddress ] else resolvConf;
  # isolated-out exceptions for the resolvers (see DNS above)
  isolatedNs4 = lib.filter (a: !lib.hasInfix ":" a) cfg.dns.nameservers;
  isolatedNs6 = lib.filter (lib.hasInfix ":") cfg.dns.nameservers;

  # The one bootstrap system every slot is seeded with: nixosModules.slot
  # (./slot, the module deployed guests import too) and nothing
  # slot-specific (see "Evaluation cost" above): hostName "" keeps the one
  # nspawn sets, root's keys and the host key come from files the host binds
  # in at these paths (the ones ./slot names).
  slotKeysPath = "/var/lib/container-slot/authorized_keys";
  slotHostKeyPath = "/var/lib/container-slot/ssh_host_ed25519_key";
  bootstrap =
    (pkgs.nixos {
      imports = [ ./slot ];
      networking.hostName = "";
      system.stateVersion = config.system.stateVersion;
    }).toplevel;

  seed =
    name: slot:
    pkgs.writeShellScript "container-slot-seed-${name}" ''
      mkdir -p ${nixStateStub}/{db,daemon-socket,profiles,gcroots}
      if [ ! -e ${profileDir name}/system ]; then
        mkdir -p ${profileDir name}
        ${config.nix.package}/bin/nix-env -p ${profileDir name}/system \
          --set ${if slot.initialSystem != null then slot.initialSystem else bootstrap}
      fi
    '';

  uidBase = slot: 1610612736 + slot.id * 65536;

  shareName = path: lib.removePrefix "-" (lib.replaceStrings [ "/" ] [ "-" ] path);
  slotRun = name: "/run/container-slots/${name}";
  shareMount = name: path: "${slotRun name}/${shareName path}";
  slotKeys = name: "${slotRun name}/authorized_keys";
  slotHostKey = name: "${slotRun name}/ssh_host_ed25519_key";
  # The host-side home of a slot's host key: root's, outside the slot's
  # tree, so no reset or deploy touches it.
  hostKeysDir = "/var/lib/container-slots/host-keys";
  hostKeyDir = name: "${hostKeysDir}/${name}";
  # The slot's /tmp: a host directory instead of nspawn's tmpfs, so it lives
  # wherever the host's /tmp does (e.g. disk, emptied at boot) and not in
  # RAM. Owned by the slot's root; the 0700 parent keeps host users out.
  slotTmp = name: "/tmp/.slots/${name}";
  shareUnit = name: path: "container-slot-${name}-${shareName path}";
  containerRoot = name: "/var/lib/nixos-containers/${name}";

  # forwardPorts / hostOnlyPorts (see the module header)
  privateV4 = "10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 127.0.0.0/8";
  portSlots = lib.filterAttrs (_: s: s.forwardPorts != [ ] || s.hostOnlyPorts != [ ]) cfg.slots;
  hostOnlySlots = lib.filterAttrs (_: s: s.hostOnlyPorts != [ ]) cfg.slots;
  forwarding = lib.any (s: s.forwardPorts != [ ]) (lib.attrValues cfg.slots);
  # next to an iptables firewall: a unit loads the table (see the header)
  portsUnit = portSlots != { } && !config.networking.nftables.enable;
  uidOf = u: toString config.users.users.${u}.uid;
  portsTable = ''
    chain prerouting {
      type nat hook prerouting priority dstnat - 10; policy accept;
      ${lib.concatStrings (
        lib.mapAttrsToList (
          _: slot:
          lib.concatMapStrings (f: ''
            iifname "${cfg.bridge}" fib daddr . iif type local ip saddr != { ${privateV4} } tcp dport ${toString f.port} dnat ip to ${slot.ipv4Address}:${
              toString (if f.slotPort == null then f.port else f.slotPort)
            }
          '') slot.forwardPorts
        ) portSlots
      )}
    }
    chain forward {
      type filter hook forward priority filter - 10; policy accept;
      ${lib.concatStrings (
        lib.mapAttrsToList (
          _: slot:
          lib.concatMapStrings (p: ''
            ip daddr ${slot.ipv4Address} tcp dport ${toString p.port} reject with tcp reset
            ip6 daddr ${ipv6Of slot} tcp dport ${toString p.port} reject with tcp reset
          '') slot.hostOnlyPorts
        ) hostOnlySlots
      )}
    }
    chain output {
      type filter hook output priority filter - 10; policy accept;
      ${lib.concatStrings (
        lib.mapAttrsToList (
          _: slot:
          lib.concatMapStrings (
            p:
            let
              # no users: nobody of this host either
              others = lib.optionalString (p.users != [ ]) "meta skuid != { ${lib.concatMapStringsSep ", " uidOf p.users} } ";
            in
            ''
              ip daddr ${slot.ipv4Address} tcp dport ${toString p.port} ${others}reject with tcp reset
              ip6 daddr ${ipv6Of slot} tcp dport ${toString p.port} ${others}reject with tcp reset
            ''
          ) slot.hostOnlyPorts
        ) hostOnlySlots
      )}
    }
  '';
  # checked at build time, like nixpkgs' own nftables ruleset
  portsRuleset = pkgs.writeTextFile {
    name = "container-slots-ports.nft";
    text = ''
      table inet container-slots-ports
      delete table inet container-slots-ports
      table inet container-slots-ports {
      ${portsTable}
      }
    '';
    checkPhase = ''
      # the delete needs a table to exist: check the definition alone
      tail -n +3 "$target" >ruleset.conf
      export NIX_REDIRECTS=/etc/protocols=${pkgs.buildPackages.iana-etc}/etc/protocols:/etc/services=${pkgs.buildPackages.iana-etc}/etc/services
      LD_PRELOAD="${pkgs.buildPackages.libredirect}/lib/libredirect.so ${pkgs.buildPackages.lklWithFirewall.lib}/lib/liblkl-hijack.so" \
        ${pkgs.buildPackages.nftables}/bin/nft --check --file ruleset.conf
    '';
  };

  # rootKeys (see the module header): run inside the slot as its root.
  # Rewrites only the marked block, atomically (temp file + rename in
  # /root/.ssh), and keeps every other line as it was.
  rootKeysBegin = "# BEGIN container-slots rootKeys (host-managed, rewritten)";
  rootKeysEnd = "# END container-slots rootKeys";
  rootKeysScript =
    name: keys:
    pkgs.writeShellScript "container-slot-${name}-root-keys" ''
      set -eu
      PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gawk ]}
      umask 077
      d=/root/.ssh
      f=$d/authorized_keys
      install -d -m 0700 -o 0 -g 0 "$d"
      tmp=$(mktemp "$d/.authorized_keys.XXXXXX")
      trap 'rm -f "$tmp"' EXIT
      if [ -f "$f" ]; then
        awk -v b=${lib.escapeShellArg rootKeysBegin} -v e=${lib.escapeShellArg rootKeysEnd} '
          $0 == b { skip = 1; next }
          $0 == e { skip = 0; next }
          !skip
        ' "$f" >"$tmp"
      fi
      ${lib.optionalString (keys != [ ]) ''
        cat ${
          pkgs.writeText "container-slot-${name}-root-keys" (
            lib.concatLines ([ rootKeysBegin ] ++ keys ++ [ rootKeysEnd ])
          )
        } >>"$tmp"
      ''}
      chmod 0600 "$tmp"
      mv -f "$tmp" "$f"
      trap - EXIT
    '';
  rootKeysUnit = name: "container-slot-${name}-root-keys";

  # managedFiles (see the module header): run inside the slot as its root.
  # Each file via temp + rename; entries no longer listed are removed.
  managedDir = "/var/lib/container-slot/managed";
  managedFilesScript =
    name: files:
    pkgs.writeShellScript "container-slot-${name}-files" ''
      set -eu
      PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.findutils ]}
      d=${managedDir}
      install -d -m 0755 -o 0 -g 0 /var/lib/container-slot
      if [ -L "$d" ]; then rm -f "$d"; fi
      install -d -m 0755 -o 0 -g 0 "$d"
      ${lib.concatStrings (
        lib.mapAttrsToList (file: content: ''
          tmp=$(mktemp "$d/.${file}.XXXXXX")
          cat ${pkgs.writeText "container-slot-${name}-${file}" content} >"$tmp"
          chmod 0444 "$tmp"
          mv -f "$tmp" "$d/"${lib.escapeShellArg file}
        '') files
      )}
      find "$d" -mindepth 1 -maxdepth 1 ${
        lib.concatMapStringsSep " " (f: "! -name ${lib.escapeShellArg f}") (lib.attrNames files)
      } -exec rm -rf -- {} +
    '';
  filesUnit = name: "container-slot-${name}-files";

  # publishBins (see the module header): host root resolves the slot's
  # current system's sw/bin/<bin> and links it under binsDir, accepting only
  # a regular file at /nix/store/<hash>-<name>/bin/<bin>.
  binsDir = "/run/container-slot-bins";
  binsUnit = name: "container-slot-${name}-bins";
  binsScript =
    name: bins:
    pkgs.writeShellScript "container-slot-${name}-bins" ''
      set -u
      PATH=${lib.makeBinPath [ pkgs.coreutils ]}
      out=${binsDir}/${name}
      install -d -m 0755 "$out"
      sys=$(timeout 10 readlink -f -- ${profileDir name}/system) || sys=
      for b in ${lib.escapeShellArgs bins}; do
        t=
        if [ -n "$sys" ]; then
          t=$(timeout 10 readlink -f -- "$sys/sw/bin/$b") || t=
        fi
        if [[ "$t" =~ ^/nix/store/[0-9a-z]{32}-[A-Za-z0-9+._?=-]+/bin/[A-Za-z0-9_.+-]+$ ]] \
          && [ "''${t##*/}" = "$b" ] && [ -f "$t" ] && [ ! -L "$t" ]; then
          ln -sfn -- "$t" "$out/.$b.new"
          mv -Tf -- "$out/.$b.new" "$out/$b"
        else
          echo "container-slots: ${name}: no publishable $b in the slot's system (got '$t'); removing it" >&2
          rm -f -- "$out/$b"
        fi
      done
      for f in "$out"/* "$out"/.*; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        case "''${f##*/}" in
          . | ..${lib.concatMapStrings (b: " | ${lib.escapeShellArg b}") bins}) ;;
          *) rm -f -- "$f" ;;
        esac
      done
    '';

  publishingSlots = lib.filterAttrs (_: s: s.publishBins != [ ]) cfg.slots;
  # publishBins: re-resolve whenever the slot deploys a new system (the
  # profile's links change) besides every switch of this host. A deploy
  # makes the new generation's link and moves `system` onto it a moment
  # later, often while the run the first one started is still going.
  binsWatch =
    name: slot:
    watchedPath {
      name = binsUnit name;
      paths = [ (profileDir name) ];
      service = {
        description = "Publish binaries of slot ${name} to this host";
        # Root, reading only links of the slot's profile; writes only
        # under binsDir.
        serviceConfig = {
          Type = "oneshot";
          ExecStart = binsScript name slot.publishBins;
          TimeoutStartSec = "1min";
          ProtectSystem = "strict";
          ReadWritePaths = [ binsDir ];
          PrivateNetwork = true;
          NoNewPrivileges = true;
          CapabilityBoundingSet = [ "CAP_DAC_READ_SEARCH" ];
        };
      };
    };

  # A unit that runs `script` inside the running slot as its root, after
  # every start of the slot and every change of the script (see root keys in
  # the module header).
  inSlotUnit = name: unit: description: what: script: {
    description = "${description} in slot ${name}";
    # Started with the slot (each start: stopping the slot stops this
    # too) and by multi-user.target, so a switch starts it when new and
    # restarts it when its content changed, while the slot runs. A
    # stopped slot is skipped (ExecCondition), never started; the slot
    # itself is never restarted for this.
    wantedBy = [
      "container@${name}.service"
      "multi-user.target"
    ];
    partOf = [ "container@${name}.service" ];
    after = [ "container@${name}.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = "5min";
      ExecCondition = "${config.systemd.package}/bin/systemctl is-active --quiet container@${name}.service";
    };
    # The guest's systemd answers once its init is up; wait for it
    # (polling, 1 s steps), then run the script there as its root.
    script = ''
      for _ in $(seq 1 240); do
        if ${config.systemd.package}/bin/systemd-run -M ${name} --quiet --wait --collect \
          ${pkgs.coreutils}/bin/true </dev/null >/dev/null 2>&1; then
          # No --pipe: the guest gets none of this unit's fds (its
          # output stays in the guest's journal); --wait still
          # returns the script's result.
          exec ${config.systemd.package}/bin/systemd-run -M ${name} --quiet --wait --collect \
            --unit=${unit} ${script} </dev/null
        fi
        sleep 1
      done
      echo "container-slots: ${name}: the slot's systemd never answered; ${what} not updated" >&2
      exit 1
    '';
    path = [ pkgs.coreutils ];
  };

  # Before the slot starts, as host root, with the slot stopped: refuse a
  # root tree with planted symlinks (see "the root tree" above), create the
  # share mount points (owned by the share's account, which fusermount
  # requires), and put the slot's authorized_keys and host key in place
  # (owned by the slot's root, see first boot above). findmnt reads
  # mountinfo only: nothing here may stat a FUSE mount whose NFS source
  # might hang.
  slotPrep =
    name: slot:
    let
      owner = toString (uidBase slot);
      keyDir = hostKeyDir name;
      addresses = lib.concatStringsSep "," (
        lib.optional (slot.mode == "isolated") "10.43.${toString slot.id}.2" ++ [ (ipv6Of slot) ]
      );
    in
    pkgs.writeShellScript "container-slot-prep-${name}" ''
      set -eu
      PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.util-linux pkgs.openssh ]}

      root=${containerRoot name}
      if [ -L "$root" ]; then
        echo "container-slots: ${name}: $root is a symlink, not starting" >&2
        exit 1
      fi
      # Parents first: once a directory is known not to be a link, the
      # next check below it cannot be steered either.
      for p in usr usr/bin etc var var/lib var/lib/private root; do
        if [ -L "$root/$p" ]; then
          echo "container-slots: ${name}: /$p in the slot is a symlink; the start script would follow it as host root. Not starting; reset the slot (hard) to recover." >&2
          exit 1
        fi
      done
      # Replaced by a copy at start anyway; dangling, touch would create
      # its target on this host.
      if [ -L "$root/etc/resolv.conf" ]; then
        rm -f "$root/etc/resolv.conf"
      fi
      if [ -L "$root/etc/machine-id" ]; then
        echo "container-slots: ${name}: removing the /etc/machine-id link" >&2
        rm -f "$root/etc/machine-id"
      fi${lib.optionalString (slot.initialConfig != null) ''

        # initialConfig: the slot's /etc/nixos while it has no system yet
        # (seeded right after this), into a fresh directory of our own,
        # renamed into place: never through anything the slot left there.
        if [ ! -e ${profileDir name}/system ] && [ ! -e "$root/etc/nixos" ] && [ ! -L "$root/etc/nixos" ]; then
          install -d -m 0755 "$root/etc"
          tmp=$(mktemp -d "$root/etc/.nixos.XXXXXX")
          cp -r --no-preserve=mode ${slot.initialConfig}/. "$tmp/"
          chmod 0755 "$tmp"
          mv -T "$tmp" "$root/etc/nixos"
        fi''}

      install -d -m 0711 /run/container-slots ${slotRun name}
      install -m 0444 -o ${owner} -g ${owner} \
        ${pkgs.writeText "container-slot-${name}-keys" (lib.concatLines slot.deployKeys)} \
        ${slotKeys name}${lib.optionalString (slot.deployKeyFiles != [ ]) ''

          # Read as root into a file the slot's root reads: only a regular
          # file owned by root, opened without following a link (whoever
          # can write its directory cannot point it at another file).
          for f in ${lib.escapeShellArgs slot.deployKeyFiles}; do
            if [ -L "$f" ] || [ ! -f "$f" ] || [ "$(stat -c %u -- "$f")" != 0 ]; then
              echo "container-slots: ${name}: $f is not a regular file owned by root, not starting" >&2
              exit 1
            fi
            dd if="$f" iflag=nofollow status=none >>${slotKeys name}
          done''}

      install -d -m 0755 /var/lib/container-slots ${hostKeysDir} ${keyDir}${lib.optionalString (slot.hostKeyFile != null) ''

        # A fixed host key (a secret file of this host's, e.g. a clan var):
        # copied over the generated one at every start, so clients can pin
        # it before the slot ever ran.
        if [ -L ${lib.escapeShellArg slot.hostKeyFile} ] || [ ! -s ${lib.escapeShellArg slot.hostKeyFile} ]; then
          echo "container-slots: ${name}: hostKeyFile ${slot.hostKeyFile} is missing or a symlink, not starting" >&2
          exit 1
        fi
        install -m 0600 ${lib.escapeShellArg slot.hostKeyFile} ${keyDir}/ssh_host_ed25519_key.new
        ssh-keygen -y -f ${keyDir}/ssh_host_ed25519_key.new >${keyDir}/ssh_host_ed25519_key.pub.new
        mv ${keyDir}/ssh_host_ed25519_key.new ${keyDir}/ssh_host_ed25519_key
        mv ${keyDir}/ssh_host_ed25519_key.pub.new ${keyDir}/ssh_host_ed25519_key.pub''}
      if [ ! -s ${keyDir}/ssh_host_ed25519_key ] || [ ! -s ${keyDir}/ssh_host_ed25519_key.pub ]; then
        rm -f ${keyDir}/ssh_host_ed25519_key ${keyDir}/ssh_host_ed25519_key.pub
        ssh-keygen -q -t ed25519 -N "" -C ${name} -f ${keyDir}/ssh_host_ed25519_key
      fi
      install -m 0400 -o ${owner} -g ${owner} ${keyDir}/ssh_host_ed25519_key ${slotHostKey name}
      read -r type key _ <${keyDir}/ssh_host_ed25519_key.pub
      echo "${addresses} $type $key" >${keyDir}/known_hosts.new
      chmod 0444 ${keyDir}/known_hosts.new
      mv ${keyDir}/known_hosts.new ${keyDir}/known_hosts

      ${lib.concatStrings (
        lib.mapAttrsToList (path: share: ''
          m=${shareMount name path}
          findmnt -rn --mountpoint "$m" >/dev/null || install -d -m 0700 -o ${share.user} "$m"
        '') slot.shares
      )}
    '';

  shareOptions = {
    options = {
      source = mkOption {
        type = types.str;
        example = "/vault/parquet";
        description = "Host directory served into the slot.";
      };
      user = mkOption {
        type = types.str;
        description = "Host account every operation on `source` runs as; its rights are the slot's rights.";
      };
      readOnly = mkOption {
        type = types.bool;
        default = false;
        description = "Serve the share read-only (bindfs `-o ro` and a read-only bind into the slot), whatever `user` may do on `source`.";
      };
    };
  };

  slotOptions = slotArgs: {
    options = {
      id = mkOption {
        type = types.ints.between 1 254;
        description = ''
          Stable slot number; derives the slot's addresses (v6
          <ipv6Prefix>::5107:<id hex>, isolated v4 10.43.<id>.2). Never
          reuse or renumber: the router allow rule is keyed on the address.
        '';
      };
      mode = mkOption {
        type = types.enum [
          "isolated"
          "lan"
        ];
        description = "isolated: public v6 + outbound internet only. lan: a peer on the local network, also on its public v6.";
      };
      memoryMax = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "4G";
        description = ''
          MemoryMax= of container@<slot> (the slot's processes; not its nix
          builds): a runaway guard well above the slot's normal peak, never
          a working limit (header: Memory limits never stall the host).
        '';
      };
      memorySwapMax = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "4G";
        description = "MemorySwapMax= of container@<slot>.";
      };
      oomScoreAdjust = mkOption {
        type = types.nullOr (types.ints.between (-1000) 1000);
        default = null;
        example = 300;
        description = ''
          OOMScoreAdjust= of container@<slot>, inherited by every process in
          the slot: positive makes them the kernel OOM killer's earlier
          choice. Only raising works from inside a slot (its user namespace
          may not lower it), so a negative value here is the floor for the
          slot's own essentials too.
        '';
      };
      managedOOMPreference = mkOption {
        type = types.nullOr (
          types.enum [
            "none"
            "avoid"
            "omit"
          ]
        );
        default = null;
        description = ''
          ManagedOOMPreference= of container@<slot>: whether systemd-oomd,
          killing a whole cgroup under memory pressure, should skip
          ("avoid": only as the last candidate; "omit": never) this slot.
        '';
      };
      memoryLow = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "6G";
        description = ''
          MemoryLow= of container@<slot>: memory the kernel reclaims from
          the slot only after everything unprotected. It protects only as
          far as every ancestor cgroup allows, so machine.slice needs a
          MemoryLow= of its own (systemd.slices.machine).
        '';
      };
      cpuWeight = mkOption {
        type = types.nullOr (types.either (types.ints.between 1 10000) (types.enum [ "idle" ]));
        default = cfg.cpuWeight;
        defaultText = lib.literalExpression "config.services.container-slots.cpuWeight";
        example = "idle";
        description = ''
          CPUWeight= of container@<slot> among its sibling slots; "idle"
          (cpu.idle) for a slot of pure batch work: it gets every idle core
          and yields at once when anything else wants one. Null keeps
          systemd's 100.
        '';
      };
      pressureKill = {
        enable = mkOption {
          type = types.bool;
          default = slotArgs.config.memoryMax != null;
          defaultText = lib.literalExpression "memoryMax != null";
          description = ''
            systemd-oomd watches container@<slot> (ManagedOOMMemoryPressure=
            kill): when the slot spends `limit` of its time stalled on memory
            for `duration`, oomd kills the leaf cgroup inside it that
            reclaims most (a job pressing on its limit), instead of letting
            reclaim burn the host's CPU for as long as the job lives. On by
            default for every slot with a memoryMax.
          '';
        };
        limit = mkOption {
          type = types.str;
          default = cfg.pressureKill.limit;
          defaultText = lib.literalExpression "config.services.container-slots.pressureKill.limit";
          description = "ManagedOOMMemoryPressureLimit= (memory.pressure full avg10).";
        };
        duration = mkOption {
          type = types.str;
          default = cfg.pressureKill.duration;
          defaultText = lib.literalExpression "config.services.container-slots.pressureKill.duration";
          description = "ManagedOOMMemoryPressureDurationSec=.";
        };
      };
      deployKeys = mkOption {
        type = types.listOf types.str;
        default = cfg.deployKeys;
        defaultText = lib.literalExpression "config.services.container-slots.deployKeys";
        description = "SSH keys for root in this slot's bootstrap system (the bind-mounted authorized_keys, see the module header).";
      };
      deployKeyFiles = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Runtime paths of further authorized_keys files for root in this slot's bootstrap system (keys made at runtime), appended to deployKeys at every start. Each must be a regular file owned by root (not a symlink), or the slot does not start.";
      };
      hostKeyFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "/run/secrets/vars/slot-ssh-host/ssh_host_ed25519_key";
        description = "Runtime path of a fixed ed25519 host key for the slot (a secret file of this host, never a store path), used instead of the one generated here, so clients can pin it in advance. null: generated once on first start.";
      };
      autoStart = mkOption {
        type = types.bool;
        default = true;
        description = "Start the slot at boot. Off: container@<slot> starts only when something starts it.";
      };
      restartIfChanged = mkOption {
        type = types.nullOr types.bool;
        default = null;
        description = "Restart a running slot at a switch when container@<slot> changed or a unit restart is requested for it (a clan var's restartUnits naming container@<slot>.service, e.g. one of its `credentials`). null: as nixpkgs has it, on with `autoStart`, off without (nixpkgs builds non-autoStart containers from its template, which has it off, so a rotated credential would wait for a manual restart). Set true on a non-autoStart slot whose credentials rotate; it then also restarts when its unit changes (a nixpkgs bump of the container start script).";
      };
      publicIPv4Ports = mkOption {
        type = types.listOf types.port;
        default = [ ];
        example = [
          14040
          14041
        ];
        description = "TCP ports of the public IPv4 (on `publicIPv4Interface`) DNATed to the same port of this isolated slot.";
      };
      allowTo = mkOption {
        type = types.listOf (
          types.submodule {
            options = {
              address = mkOption {
                type = types.str;
                example = "2001:db8::1";
                description = "One IPv6 address (no prefix) in the LAN /64, written with `ipv6Prefix` as its first groups (asserted).";
              };
              ports = mkOption {
                type = types.nonEmptyListOf types.port;
                description = "TCP ports of that address.";
              };
            };
          }
        );
        default = [ ];
        example = [
          {
            address = "2001:db8::5107:1";
            ports = [ 8410 ];
          }
        ];
        description = "Exceptions for an isolated slot: TCP to exactly these v6 addresses and ports, even on the LAN or another slot, routed the host's way instead of `isolatedEgress` (see the module header).";
      };
      shares = mkOption {
        type = types.attrsOf (types.submodule shareOptions);
        default = { };
        example = {
          "/vault/parquet" = {
            source = "/vault/parquet";
            user = "slot-foo";
          };
        };
        description = "Host directories served into the slot, keyed by their path inside it (see the module header).";
      };
      rootKeys = mkOption {
        type = types.nullOr (types.listOf types.str);
        default = null;
        example = [ ''from="2001:db8::1" ssh-ed25519 AAAA... someone@host'' ];
        description = ''
          authorized_keys lines (options included) kept in a marked block of
          the running guest's /root/.ssh/authorized_keys, for a deployed
          guest whose sshd ignores the host-provided keys file (see the
          module header). `[ ]` empties the block (revoke that way); null
          never touches it, so going back to null leaves the last block.
        '';
      };
      managedFiles = mkOption {
        # Names checked in the assertions (attrsOf cannot type its names).
        type = types.attrsOf types.str;
        default = { };
        example = {
          api-clients = "alice 6b86b273ff34fce19d6b804eff5a3f5747ada4eaa22f1d49c01e52ddb7875b4b\n";
        };
        description = ''
          Public files kept in the running guest at
          ${managedDir}/<name> (file name -> content; see the module
          header). The content lands in the Nix store: never a secret.
        '';
      };
      publishBins = mkOption {
        type = types.listOf (types.strMatching "[A-Za-z0-9_][A-Za-z0-9_.+-]*");
        default = [ ];
        example = [ "foo" ];
        description = ''
          Binaries of the slot's current system (sw/bin) published to this
          host as ${binsDir}/<slot>/<bin> (see the module header). They
          are the slot's code: run them sandboxed.
        '';
      };
      credentials = mkOption {
        # IDs checked in the assertions (attrsOf cannot type its names).
        type = types.attrsOf types.str;
        default = { };
        example = {
          api-key = "/run/secrets/vars/foo/key";
        };
        description = "System credentials for the slot: credential ID -> host runtime path of the file (never a store path), read at every start (see the module header).";
      };
      startedBy = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "zfs-unlock.service" ];
        description = "Units the slot (and its storage unit) starts after and with, e.g. the one that unlocks an encrypted pool; usually with autoStart off.";
      };
      initialSystem = mkOption {
        type = types.nullOr types.package;
        default = null;
        description = "NixOS toplevel the slot is seeded with while it has no system (instead of the bootstrap); the slot's own from then on.";
      };
      initialConfig = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = "Directory copied to the slot's /etc/nixos while it has no system yet (the source of `initialSystem`); the slot's own from then on.";
      };
      ipv4Address = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "192.168.1.12";
        description = "A lan slot's static v4 on the LAN, set by its own guest config (this host does not assign it); needed by forwardPorts and hostOnlyPorts.";
      };
      forwardPorts = mkOption {
        type = types.listOf (
          types.submodule {
            options = {
              port = mkOption {
                type = types.port;
                description = "TCP port of this host's own addresses.";
              };
              slotPort = mkOption {
                type = types.nullOr types.port;
                default = null;
                description = "Port in the slot; null: the same.";
              };
            };
          }
        );
        default = [ ];
        example = [ { port = 22; } ];
        description = "TCP to this host arriving on the bridge from outside the private ranges, DNATed to the slot's `ipv4Address` (see the module header).";
      };
      hostOnlyPorts = mkOption {
        type = types.listOf (
          types.submodule {
            options = {
              port = mkOption {
                type = types.port;
                description = "TCP port of the slot.";
              };
              users = mkOption {
                type = types.listOf types.str;
                description = "This host's users allowed to connect (each with a fixed uid); `[ ]`: nobody, the port is the slot's own.";
              };
            };
          }
        );
        default = [ ];
        example = [
          {
            port = 8080;
            users = [ "nginx" ];
          }
        ];
        description = "Ports of the slot reachable only from these users of this host; forwarded and bridged connections are rejected (see the module header).";
      };
    };
  };
in
{
  imports = [ ./container-slots-storage ];

  options.services.container-slots = {
    enable = lib.mkEnableOption "container slots (bridges the uplink)";
    cpuWeight = mkOption {
      type = types.nullOr (types.either (types.ints.between 1 10000) (types.enum [ "idle" ]));
      default = 50;
      description = ''
        Default CPUWeight= of every slot (slots.<name>.cpuWeight): below
        the 100 of its siblings that are not slots (other containers in
        machine.slice), so it loses under contention there. With idle
        cores a weight bounds nothing, reclaim included; no CPUQuota:
        free CPU stays usable.
      '';
    };
    pressureKill = {
      limit = mkOption {
        type = types.str;
        default = "50%";
        description = ''
          Default slots.<name>.pressureKill.limit: a slot whose tasks are
          all stalled on memory half the time for `duration` is thrashing,
          not working (seen: 93 %; a test hog at its memoryMax with swap
          stayed under 80 % and was never killed at that limit).
        '';
      };
      duration = mkOption {
        type = types.str;
        default = "20s";
        description = "Default slots.<name>.pressureKill.duration.";
      };
    };
    uplink = mkOption {
      type = types.str;
      example = "enp6s0";
      description = "Physical LAN NIC; becomes a port of `bridge`.";
    };
    uplinkMac = mkOption {
      type = types.strMatching "([0-9a-f]{2}:){5}[0-9a-f]{2}";
      description = "The uplink's MAC, given to the bridge so the host keeps its DHCP lease and SLAAC address.";
    };
    deployKeys = mkOption {
      type = types.listOf types.str;
      description = "Default `deployKeys` of every slot: root's keys in the bootstrap system a slot starts with. Used only until a slot's first deploy; deployed guests own their keys.";
    };
    hostKeysDir = mkOption {
      type = types.str;
      readOnly = true;
      default = hostKeysDir;
      description = "Where each slot's host key lives on this host: <hostKeysDir>/<slot>/ssh_host_ed25519_key, and known_hosts (the slot's addresses and that key, written at every start; see the module header).";
    };
    isolatedEgress = mkOption {
      type = types.nullOr (
        types.submodule {
          options = {
            interface = mkOption {
              type = types.str;
              example = "wg-mullvad";
              description = "The only interface isolated slots' own connections may leave through (masqueraded to its addresses).";
            };
            table = mkOption {
              type = types.ints.positive;
              example = 51830;
              description = "Routing table whose default routes (v4 and v6) leave through `interface`.";
            };
          };
        }
      );
      default = null;
      description = ''
        Route every connection an isolated slot opens through `table` and
        drop it on any interface but `interface` (kill switch). null: the
        slots' own connections leave over `bridge`, v4 masqueraded.
        Connections that come in keep answering the way they came.
        Needs a loose reverse-path filter (asserted): the mark is set
        before the firewall's rpfilter runs, so a strict one looks the
        slot's source up in `table`, finds `interface` instead of the
        slot's veth and drops every packet the slot opens.
      '';
    };
    isolatedBlockedDestinations = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "2405:9800:b014::/64" ];
      description = "Extra v4/v6 destinations isolated slots must not reach, beyond the LAN and private ranges (e.g. the routers' WAN side).";
    };
    publicIPv4Interface = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "wg-v4fwd";
      description = "Link the public IPv4 arrives on; slots' `publicIPv4Ports` are forwarded from it. Whatever brings the address there must route the forwarded connections' replies back the way they came.";
    };
    foreignMarks = mkOption {
      type = types.attrsOf types.int;
      default = { };
      example = {
        ipv4-forward = 268435456;
      };
      description = "Further fwmarks (and masks) in use on this host, by owner, beyond the Mullvad app's and tailscale's; the slots' egress mark 0x02000000 must share no bit with any of them (asserted).";
    };
    bridge = mkOption {
      type = types.str;
      default = "br0";
      description = "LAN bridge that carries the host's own address and the lan slots.";
    };
    lanIPv4 = mkOption {
      type = types.str;
      example = "192.168.8.0/24";
      description = "The LAN's v4 subnet (isolated slots must not reach it).";
    };
    ipv6Prefix = mkOption {
      type = types.str;
      example = "2001:db8:1:2";
      description = "First four groups of the LAN /64 the router advertises; slot addresses live in it.";
    };
    slots = mkOption {
      type = types.attrsOf (types.submodule slotOptions);
      default = { };
      description = "Slots by name (<= 11 chars: nspawn's host veth names are ve-/vb-<name>, capped at 15).";
    };
    dns = {
      nameservers = mkOption {
        type = types.nonEmptyListOf types.str;
        default = [
          "9.9.9.9"
          "2620:fe::fe"
          "149.112.112.112"
        ];
        example = [ "10.64.0.1" ];
        description = ''
          Resolvers in the isolated slots' resolv.conf, and in the lan slots'
          unless `lanHostResolver` is set. Isolated slots may reach exactly
          these addresses on port 53 (UDP, TCP) through their way out,
          even inside the private ranges they are otherwise denied (e.g. a
          VPN's in-tunnel resolver behind `isolatedEgress`).
        '';
      };
      lanHostResolver = mkOption {
        type = types.bool;
        default = false;
        description = ''
          lan slots ask this host's resolver at `hostResolverAddress`
          instead of `nameservers`. The address is added to the bridge
          (deprecated, so the host never sends from it), and its port 53
          is opened to the lan slots' MACs. The deployment must run a
          resolver listening there.
        '';
      };
      hostResolverAddress = mkOption {
        type = types.str;
        readOnly = true;
        default = hostResolverAddress;
        defaultText = lib.literalExpression ''"''${ipv6Prefix}::5107:0"'';
        description = "Where the lan slots expect this host's resolver with `lanHostResolver` (in the LAN /64, on the bridge).";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions =
      lib.mapAttrsToList (name: _: {
        assertion = builtins.stringLength name <= 11;
        message = "services.container-slots.slots.${name}: slot names must be <= 11 chars";
      }) cfg.slots
      ++ lib.mapAttrsToList (name: slot: {
        assertion = lib.count (s: s.id == slot.id) (lib.attrValues cfg.slots) == 1;
        message = "services.container-slots.slots.${name}: id ${toString slot.id} is not unique";
      }) cfg.slots
      ++ lib.mapAttrsToList (name: slot: {
        # one physical line each, never a marker: a newline would smuggle
        # in a further key line past whatever checked the entry
        assertion =
          slot.rootKeys == null
          || lib.all (
            l: builtins.match "[^\n\r]+" l != null && l != rootKeysBegin && l != rootKeysEnd
          ) slot.rootKeys;
        message = "services.container-slots.slots.${name}.rootKeys: each entry is one non-empty line (no newline, not a block marker)";
      }) cfg.slots
      ++ lib.mapAttrsToList (name: slot: {
        assertion = slot.publicIPv4Ports == [ ] || (slot.mode == "isolated" && cfg.publicIPv4Interface != null);
        message = "services.container-slots.slots.${name}: publicIPv4Ports need mode isolated and publicIPv4Interface";
      }) cfg.slots
      ++ lib.mapAttrsToList (name: slot: {
        assertion =
          slot.allowTo == [ ]
          || (
            slot.mode == "isolated"
            # one address (no prefix), inside the LAN /64 (written with
            # `ipv6Prefix` as its first groups): an address beyond it would
            # leave unmarked over the home uplink, past `isolatedEgress`
            && lib.all (
              a:
              builtins.match "[0-9a-fA-F:]+" a.address != null
              && lib.hasPrefix (lib.toLower "${cfg.ipv6Prefix}:") (lib.toLower a.address)
            ) slot.allowTo
          );
        message = "services.container-slots.slots.${name}.allowTo: only for mode isolated, each address one plain IPv6 address in ${cfg.ipv6Prefix}::/64";
      }) cfg.slots
      ++ lib.mapAttrsToList (name: slot: {
        assertion = (slot.forwardPorts == [ ] && slot.hostOnlyPorts == [ ]) || (slot.mode == "lan" && slot.ipv4Address != null);
        message = "services.container-slots.slots.${name}: forwardPorts and hostOnlyPorts need mode lan and ipv4Address";
      }) cfg.slots
      ++ lib.concatLists (
        lib.mapAttrsToList (
          name: slot:
          map (u: {
            assertion = config.users.users ? ${u} && config.users.users.${u}.uid != null;
            message = "services.container-slots.slots.${name}.hostOnlyPorts: user ${u} needs a fixed uid";
          }) (lib.concatMap (p: p.users) slot.hostOnlyPorts)
        ) cfg.slots
      )
      ++ lib.concatLists (
        lib.mapAttrsToList (
          name: slot:
          lib.concatLists (
            lib.mapAttrsToList (id: path: [
              {
                # systemd's credential names, conservatively: one path
                # component, no leading dot (so neither "." nor "..")
                assertion = builtins.match "[A-Za-z0-9_-][A-Za-z0-9_.-]*" id != null;
                message = "services.container-slots.slots.${name}.credentials: '${id}' is not a valid credential ID ([A-Za-z0-9_.-], no leading dot)";
              }
              {
                assertion = lib.hasPrefix "/" path && !lib.hasPrefix "/nix/store" path;
                message = "services.container-slots.slots.${name}.credentials.${id}: ${path} is not an absolute runtime path; a credential is a secret, never a store path";
              }
            ]) slot.credentials
          )
        ) cfg.slots
      )
      ++ lib.concatLists (
        lib.mapAttrsToList (
          name: slot:
          map (file: {
            assertion = builtins.match "[A-Za-z0-9_-][A-Za-z0-9_.-]*" file != null;
            message = "services.container-slots.slots.${name}.managedFiles: '${file}' is not a plain file name ([A-Za-z0-9_.-], no leading dot)";
          }) (lib.attrNames slot.managedFiles)
        ) cfg.slots
      )
      ++ (
        let
          all = lib.concatMap (s: s.publicIPv4Ports) (lib.attrValues cfg.slots);
        in
        [
          {
            assertion = lib.length all == lib.length (lib.unique all);
            message = "services.container-slots: a publicIPv4Ports port is claimed by more than one slot";
          }
        ]
      )
      ++ lib.mapAttrsToList (owner: mark: {
        assertion = builtins.bitAnd egressMark mark == 0;
        message = "services.container-slots: the slots' egress mark overlaps ${owner}'s fwmark";
      }) otherMarks
      ++ [
        {
          # see isolatedEgress: a strict rpfilter cuts off all slot egress
          assertion =
            egress == null
            || isolated == { }
            || !config.networking.firewall.enable
            || !(lib.elem config.networking.firewall.checkReversePath [
              true
              "strict"
            ]);
          message = "services.container-slots: isolatedEgress needs networking.firewall.checkReversePath = \"loose\" (a strict check drops every packet an isolated slot opens)";
        }
      ];

    # --- the LAN bridge -------------------------------------------------
    systemd.network = {
      netdevs."20-${cfg.bridge}".netdevConfig = {
        Kind = "bridge";
        Name = cfg.bridge;
        MACAddress = cfg.uplinkMac;
      };
      # The NIC's own network (nixos-facter's 40-<uplink>) becomes a bare
      # bridge port; its DHCP/RA duties move to the bridge. Forcing
      # networkConfig also drops the DHCP=yes networkd derives from it.
      # Stage 2 only: the initrd's own 40-<uplink> (remote unlock) keeps
      # DHCP, so do not touch networking.interfaces.<uplink> instead.
      networks."40-${cfg.uplink}".networkConfig = lib.mkForce { Bridge = cfg.bridge; };
      networks."40-${cfg.bridge}" = {
        matchConfig.Name = cfg.bridge;
        DHCP = "yes";
        networkConfig = {
          IPv6PrivacyExtensions = "kernel";
          # networkd defaults RA handling off on bridges and when
          # forwarding is on; this host needs both and its own SLAAC.
          IPv6AcceptRA = true;
          IPv6ProxyNDP = isolated != { };
          IPv6ProxyNDPAddress = lib.mapAttrsToList (_: ipv6Of) isolated;
        };
        # The lan slots' resolver address (see DNS above): deprecated
        # (PreferredLifetime=0), so no connection of this host picks it as
        # source; a /128 adds no second route for the /64.
        addresses = lib.optional useHostResolver {
          Address = "${hostResolverAddress}/128";
          PreferredLifetime = "0";
        };
        # While a slot is stopped its host routes are gone; without these
        # its v4 would follow the default route and its v6 the LAN /64 (to
        # whichever LAN peer answers NDP for it). Metric above the
        # container units' own routes, which therefore win while it runs.
        routes = lib.optionals (isolated != { }) (
          [
            {
              Destination = "10.43.0.0/16";
              Type = "unreachable";
              Metric = failClosedMetric;
            }
          ]
          ++ lib.mapAttrsToList (_: slot: {
            Destination = "${ipv6Of slot}/128";
            Type = "unreachable";
            Metric = failClosedMetric;
          }) isolated
        );
        # The slots' own connections (marked in the container-slots nft
        # table) use the egress table. Priority 5000: ahead of the usual
        # meshes' rules (tailscale 5210+), after a deployment's early
        # source rules (e.g. 100, 101). An empty table (tunnel down) falls
        # through to main, where the kill switch drops them.
        routingPolicyRules = lib.optional (egress != null && isolated != { }) {
          FirewallMark = "${toString egressMark}/${toString egressMark}";
          Table = egress.table;
          Priority = 5000;
          Family = "both";
        };
      };
      # systemd ships 80-container-ve/vb.network, which would give the
      # slot veths a DHCP server, RAs and masquerading of their own. The
      # container units configure these links; networkd stays off them.
      networks."10-container-slots" = lib.mkIf (cfg.slots != { }) {
        matchConfig.Name = lib.concatMapStringsSep " " (n: "ve-${n} vb-${n}") (lib.attrNames cfg.slots);
        linkConfig.Unmanaged = true;
      };
      # networkd drops routes it did not create whenever it (re)starts,
      # i.e. on every host switch that touches it. The container units
      # add the host-side slot routes; keep them.
      config.networkConfig.ManageForeignRoutes = false;
    };
    # The initrd (remote unlock) runs networkd on the uplink with DHCP+RA,
    # and by default leaves its addresses and routes in place at switch
    # root. Stage 2 makes the uplink a bare bridge port and, with
    # ManageForeignRoutes off, never removes the leftovers: the initrd's RA
    # route for the LAN /64 on the uplink then competes with the bridge's
    # and wins, so neighbours in that /64 become unreachable (NDP goes out
    # a bridge port). Drop the initrd's config on the uplink when it stops.
    boot.initrd.systemd.network.networks."40-${cfg.uplink}".networkConfig.KeepConfiguration = false;
    networking.networkmanager.unmanaged = [
      "interface-name:${cfg.uplink}"
      "interface-name:${cfg.bridge}"
    ];

    # mkDefault: other modules may set the same value.
    boot.kernel.sysctl."net.ipv6.conf.all.forwarding" = lib.mkDefault 1;
    boot.kernel.sysctl."net.ipv4.conf.all.forwarding" = lib.mkDefault 1;

    # --- the slots ------------------------------------------------------
    # Aged after a day, like the users' /tmp (per-user-tmp): tmpfiles skips
    # paths that have their own line when it ages /tmp, so without an age
    # here a slot's tmp is never cleaned.
    systemd.tmpfiles.rules = [
      "d /tmp/.slots 0700 root root -"
      # the slots' roots (see the module header)
      "d /var/lib/nixos-containers 0700 root root -"
    ]
    ++ lib.mapAttrsToList (
      name: slot: "d ${slotTmp name} 1777 ${toString (uidBase slot)} ${toString (uidBase slot)} 1d"
    ) cfg.slots
    # publishBins' links (the bins unit may write only below it).
    ++ lib.optional (lib.any (s: s.publishBins != [ ]) (lib.attrValues cfg.slots)) "d ${binsDir} 0755 root root -";

    containers = lib.mapAttrs (
      name: slot:
      {
        inherit (slot) autoStart;
        privateUsers = uidBase slot;
        privateNetwork = true;
        extraFlags = [
          # Started once the guest's init runs, not once it has booted:
          # nixpkgs' post-start brings the host side of the veth up only
          # after start, so a guest whose boot waits for the network
          # (network-online.target, dhcpcd) would wait for a link the host
          # never raises and time out after a minute. Later than nixpkgs'
          # --notify-ready=yes on the command line, so it wins.
          "--notify-ready=no"
          "--bind-ro=${nixStateStub}:/nix/var/nix"
          # implied by "pick", not by a numeric base: without it the root
          # tree stays host-root-owned, i.e. nobody's inside the slot
          "--private-users-ownership=auto"
          "--bind=${slotTmp name}:/tmp"
        ]
        ++ lib.mapAttrsToList (id: path: "--load-credential=${id}:${path}") slot.credentials;
        bindMounts =
          lib.mapAttrs (path: share: {
            hostPath = shareMount name path;
            isReadOnly = share.readOnly;
          }) slot.shares
          // {
            ${slotKeysPath} = {
              hostPath = slotKeys name;
              isReadOnly = true;
            };
            ${slotHostKeyPath} = {
              hostPath = slotHostKey name;
              isReadOnly = true;
            };
          };
        # No `config`: defining it would make the containers module evaluate
        # a whole NixOS system per slot. Resolved inside the container,
        # where <profileDir> is bind-mounted on /nix/var/nix/profiles: always
        # the slot's current generation.
        path = "/nix/var/nix/profiles/system";
      }
      // (
        if slot.mode == "isolated" then
          {
            hostAddress = "10.43.${toString slot.id}.1";
            localAddress = "10.43.${toString slot.id}.2";
            hostAddress6 = hostIPv6Of slot;
            localAddress6 = ipv6Of slot;
          }
        else
          {
            hostBridge = cfg.bridge;
            localAddress6 = "${ipv6Of slot}/64";
            localMacAddress = lanMacOf slot;
          }
      )
    ) cfg.slots;

    systemd.services = lib.mkMerge [
      (lib.mapAttrs' (
        name: slot:
        lib.nameValuePair "container@${name}" {
          environment.SYSTEMD_NSPAWN_TMPFS_TMP = "0";
          # The slot's root is always containerRoot (where the prep checks
          # look and the storage dataset mounts). nixpkgs runs containers
          # from /var/lib/containers on hosts whose stateVersion predates
          # 22.05 (nas): there the slot booted from an empty tree. Only set
          # there, so other hosts' units stay as they are.
          environment.root = lib.mkIf (lib.versionOlder config.system.stateVersion "22.05") (
            lib.mkForce "${containerRoot "%i"}"
          );
          # nixpkgs gives a non-autoStart container its template's
          # restartIfChanged = false, and switch-to-configuration skips such
          # a unit even when the activation script asked for its restart
          # (../../modules/nixos/clan-vars-restart-units.nix): a rotated
          # credential never reached the slot. The slot's option decides.
          restartIfChanged = lib.mkIf (slot.restartIfChanged != null) (
            lib.mkForce slot.restartIfChanged
          );
          wantedBy = slot.startedBy;
          after = slot.startedBy ++ lib.optional (portsUnit && portSlots ? ${name}) "container-slots-ports.service";
          # fail closed: a slot with hostOnlyPorts never runs without them
          requires = lib.optional (portsUnit && hostOnlySlots ? ${name}) "container-slots-ports.service";
          wants = lib.optional (portsUnit && portSlots ? ${name}) "container-slots-ports.service";
          serviceConfig = {
            ExecStartPre = [
              "+${slotPrep name slot}"
              (seed name slot)
            ];
            # The start script copies the host's /etc/resolv.conf into the
            # slot; in this unit's mount namespace that is the slot's one.
            BindReadOnlyPaths = [
              "${if slot.mode == "lan" then lanResolvConf else resolvConf}:/etc/resolv.conf"
            ];
          }
          // lib.optionalAttrs (slot.memoryMax != null) { MemoryMax = slot.memoryMax; }
          // lib.optionalAttrs (slot.memorySwapMax != null) { MemorySwapMax = slot.memorySwapMax; }
          // lib.optionalAttrs (slot.oomScoreAdjust != null) { OOMScoreAdjust = slot.oomScoreAdjust; }
          // lib.optionalAttrs (slot.managedOOMPreference != null) {
            ManagedOOMPreference = slot.managedOOMPreference;
          }
          // lib.optionalAttrs (slot.memoryLow != null) { MemoryLow = slot.memoryLow; }
          // lib.optionalAttrs (slot.cpuWeight != null) { CPUWeight = toString slot.cpuWeight; }
          // lib.optionalAttrs slot.pressureKill.enable {
            ManagedOOMMemoryPressure = "kill";
            ManagedOOMMemoryPressureLimit = slot.pressureKill.limit;
            ManagedOOMMemoryPressureDurationSec = slot.pressureKill.duration;
          };
          # The veth's host side is the slot's v6 gateway, not an address
          # this host should speak from: the kernel prefers a source on the
          # outgoing interface, so every connection from here to the /128
          # would carry it, and the slot could not tell this host's admin
          # path from anyone else on it (./slots lets other agents
          # reach the /128). Deprecated (preferred_lft 0) it still answers
          # as the gateway, but source selection takes the uplink's global
          # address instead, as for any internet client.
          postStart = lib.mkIf (slot.mode == "isolated") (
            lib.mkAfter ''
              ip -6 addr change ${hostIPv6Of slot}/128 dev ${vethOf name} preferred_lft 0
            ''
          );
        }
      ) cfg.slots)

      (lib.concatMapAttrs (
        name: slot:
        lib.mapAttrs' (
          path: share:
          let
            mnt = shareMount name path;
            owner = toString (uidBase slot);
          in
          lib.nameValuePair (shareUnit name path) {
            description = "Share ${share.source} into slot ${name} at ${path}";
            # Started with the slot, after it (its bind of the empty mount
            # point must predate this mount), restarted and stopped with it.
            wantedBy = [ "container@${name}.service" ];
            # and again whenever it is down while the slot runs (a mount that
            # fails at once is retried at systemd's own pace)
            upheldBy = [ "container@${name}.service" ];
            # A switch must restart a changed share, not stop it first: the
            # running slot would start it again from the old unit before the
            # reload, and the new one would never run.
            stopIfChanged = false;
            partOf = [ "container@${name}.service" ];
            after = [ "container@${name}.service" ];
            unitConfig = {
              RequiresMountsFor = [ share.source ];
              StartLimitIntervalSec = 0;
            };
            # fusermount3 (setuid wrapper) mounts for the unprivileged user
            path = [ "/run/wrappers" ];
            serviceConfig = {
              User = share.user;
              ExecStart = lib.escapeShellArgs [
                "${pkgs.bindfs}/bin/bindfs"
                "-f"
                "-o"
                "allow_other${lib.optionalString share.readOnly ",ro"}"
                "--force-user=${owner}"
                "--force-group=${owner}"
                "--perms=${if share.readOnly then "a=rX" else "a+rwX"}"
                "--chown-ignore"
                "--chgrp-ignore"
                "--xattr-none"
                # The slot's umask reaches bindfs as the create mode, and on
                # an ACL'd tree the group bits are the mask: 0644 would cap
                # every group ACL (vault's own writers too) at read-only.
                "--create-with-perms=g+rwX"
                share.source
                mnt
              ];
              # -c: no canonicalisation, i.e. no stat of a possibly hung mount
              ExecStopPost = "-+${pkgs.util-linux}/bin/umount -l -c ${mnt}";
              Restart = "always";
              RestartSec = 5;
            };
          }
        ) slot.shares
      ) cfg.slots)

      (lib.mapAttrs' (
        name: slot:
        lib.nameValuePair (rootKeysUnit name) (
          inSlotUnit name "container-slot-root-keys" "Root's host-managed ssh keys" "root keys" (
            rootKeysScript name slot.rootKeys
          )
        )
      ) (lib.filterAttrs (_: s: s.rootKeys != null) cfg.slots))

      (lib.mapAttrs' (
        name: slot:
        lib.nameValuePair (filesUnit name) (
          inSlotUnit name "container-slot-files" "Host-managed files" "managed files" (
            managedFilesScript name slot.managedFiles
          )
        )
      ) (lib.filterAttrs (_: s: s.managedFiles != { }) cfg.slots))

      (lib.mkMerge (lib.mapAttrsToList (name: slot: (binsWatch name slot).services) publishingSlots))

      # forwardPorts / hostOnlyPorts next to an iptables firewall: its own
      # nft table, which the firewall's reloads leave alone.
      (lib.optionalAttrs portsUnit {
        container-slots-ports = {
          description = "Port forwards and host-only ports of the container slots";
          wantedBy = [ "multi-user.target" ];
          after = [ "firewall.service" ];
          # a changed ruleset replaces the table in one transaction, never
          # a stop/start gap without its rules
          reloadIfChanged = true;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${pkgs.nftables}/bin/nft -f ${portsRuleset}";
            ExecReload = "${pkgs.nftables}/bin/nft -f ${portsRuleset}";
            ExecStop = "${pkgs.nftables}/bin/nft delete table inet container-slots-ports";
          };
        };
      })
    ];

    systemd.paths = lib.mkMerge (
      lib.mapAttrsToList (name: slot: (binsWatch name slot).paths) publishingSlots
    );
    systemd.timers = lib.mkMerge (
      lib.mapAttrsToList (name: slot: (binsWatch name slot).timers) publishingSlots
    );

    # enable: fusermount3's setuid wrapper, which the shares mount with
    programs.fuse = lib.mkIf (lib.any (s: s.shares != { }) (lib.attrValues cfg.slots)) {
      enable = true;
      userAllowOther = true;
    };

    # --- forwardPorts / hostOnlyPorts --------------------------------------
    networking.nftables.tables.container-slots-ports = lib.mkIf (portSlots != { } && config.networking.nftables.enable) {
      family = "inet";
      content = portsTable;
    };
    boot.kernelModules = lib.mkIf (hostOnlySlots != { }) [ "br_netfilter" ];
    boot.kernel.sysctl."net.bridge.bridge-nf-call-iptables" = lib.mkIf (hostOnlySlots != { }) 1;
    boot.kernel.sysctl."net.bridge.bridge-nf-call-ip6tables" = lib.mkIf (hostOnlySlots != { }) 1;
    # A forwarded slot's replies leave the port they came in on, which is
    # intended: no redirects to the slot.
    boot.kernel.sysctl."net.ipv4.conf.${cfg.bridge}.send_redirects" = lib.mkIf forwarding 0;
    boot.kernel.sysctl."net.ipv4.conf.all.send_redirects" = lib.mkIf forwarding 0;

    # --- lan slots -> this host's resolver ---------------------------------
    # nixos-fw's input chain is the one that drops; an accept in a table of
    # our own would not override it. The lan slots' fixed MACs only: the
    # address is reachable from the whole LAN.
    networking.firewall.extraInputRules = lib.mkIf useHostResolver ''
      iifname "${cfg.bridge}" ip6 daddr ${hostResolverAddress} ether saddr { ${
        lib.concatMapStringsSep ", " lanMacOf (lib.attrValues lanSlots)
      } } meta l4proto { tcp, udp } th dport 53 accept
    '';

    # --- isolated-mode policy --------------------------------------------
    networking.nftables.tables.container-slots = lib.mkIf (isolated != { }) {
      family = "inet";
      content = ''
        # isolated slot -> this host: only what the link needs
        chain input {
          type filter hook input priority filter; policy accept;
          iifname { ${isolatedIfs} } jump isolated-to-host
        }
        chain isolated-to-host {
          ct state established,related accept
          icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } accept
          drop
        }

        ${lib.optionalString (egress != null) ''
          # Packets of connections an isolated slot opened (it sent the
          # first packet: original direction) carry egressMark, which the
          # routing rule sends into the egress table. Its answers to
          # connections that came in are reply-direction and stay unmarked,
          # so they take the main table back out the way they came.
          chain mark-egress {
            type filter hook prerouting priority mangle; policy accept;
            ${allowToRules "return"}
            iifname { ${isolatedIfs} } ct direction original meta mark set meta mark or ${toString egressMark}
          }
          # The egress link's MTU (a tunnel) is below the veth's 1500.
          chain egress-mss {
            type filter hook forward priority mangle; policy accept;
            iifname { ${isolatedIfs} } oifname "${egress.interface}" tcp flags syn tcp option maxseg size set rt mtu
          }
        ''}

        chain forward {
          type filter hook forward priority filter; policy accept;
          iifname { ${isolatedIfs} } jump isolated-out
          oifname { ${isolatedIfs} } jump isolated-in
        }
        chain isolated-out {
          ${lib.concatStrings (
            lib.mapAttrsToList (name: slot: ''
              iifname "${vethOf name}" ip saddr != 10.43.${toString slot.id}.2 drop
              iifname "${vethOf name}" ip6 saddr != ${ipv6Of slot} drop
            '') isolated
          )}
          # allowTo: exactly these LAN addresses and ports, on the bridge
          ${allowToRules "oifname \"${cfg.bridge}\" accept"}
          ${lib.optionalString (egress != null) ''
            # kill switch: the slot's own connections leave through the
            # egress link or not at all, established ones too (a route
            # change mid-connection must not move them to the uplink)
            ct direction original oifname != "${egress.interface}" drop
          ''}
          ct state established,related accept
          oifname != "${outIf}" drop
          # the slots' resolvers (dns.nameservers), even inside the ranges
          # dropped next: e.g. a VPN's in-tunnel resolver on the egress link
          ${lib.optionalString (isolatedNs4 != [ ]) ''
            ip daddr { ${lib.concatStringsSep ", " isolatedNs4} } meta l4proto { tcp, udp } th dport 53 accept
          ''}
          ${lib.optionalString (isolatedNs6 != [ ]) ''
            ip6 daddr { ${lib.concatStringsSep ", " isolatedNs6} } meta l4proto { tcp, udp } th dport 53 accept
          ''}
          ip daddr { ${cfg.lanIPv4}, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16${blocked4} } drop
          ip6 daddr { ${cfg.ipv6Prefix}::/64, fc00::/7, fe80::/10${blocked6} } drop
          accept
        }
        chain isolated-in {
          ct state established,related accept
          ${lib.concatStrings (
            lib.mapAttrsToList (name: slot: ''
              oifname "${vethOf name}" ip6 daddr ${ipv6Of slot} accept
            '') isolated
          )}
          ${lib.concatStrings (lib.mapAttrsToList (name: slot: ''
            iifname "${cfg.publicIPv4Interface}" oifname "${vethOf name}" ip daddr 10.43.${toString slot.id}.2 tcp dport { ${ports slot} } accept
          '') forwarded)}
          drop
        }

        # public IPv4 -> slot, same port; the client's address stays as the
        # source (replies must find their way back, see publicIPv4Interface)
        chain prerouting {
          type nat hook prerouting priority dstnat; policy accept;
          ${lib.concatStrings (lib.mapAttrsToList (name: slot: ''
            iifname "${cfg.publicIPv4Interface}" tcp dport { ${ports slot} } dnat ip to 10.43.${toString slot.id}.2
          '') forwarded)}
        }

        chain postrouting {
          type nat hook postrouting priority srcnat; policy accept;
          ip saddr 10.43.0.0/16 oifname "${outIf}" masquerade
          ${lib.optionalString (egress != null) ''
            ip6 saddr { ${isolatedV6s} } oifname "${outIf}" masquerade
          ''}
        }
      '';
    };
  };
}
