# roman's post-quantum ssh from som: root on Roman's two site routers
# (../../home-networks/sites.nix `pqSsh`: router-waldkirch at casa,
# router-tossa at playa), through their post-quantum dropbear on port 2222
# (../../pkgs/dropbear-pq), never the stock one on 22: `ssh
# router-waldkirch`, `ssh router-tossa`; and Roman's own account `roman` on
# nas (`ssh nas`; its OpenSSH offers the PQ hybrids first). Its own key
# (clan var hermes-agent-ssh-roman) is authorized on the routers by
# ../../modules/flake-parts/apps.site-routers-apply.nix, on nas by
# ../nas/roman-agent-ssh.nix.
#
# Downgrade-proof from this end: this client offers only the PQ hybrids
# (a server or a man in the middle offering anything else fails the
# handshake), and the host keys are pinned (routers:
# ../../home-networks/pq-host-keys.nix, a router not pinned yet is
# refused; nas: its clan openssh var). The routers have nothing else
# compiled in either. Only the key exchange needs to be PQ against
# store-now-decrypt-later; the ed25519 signatures (host and user key) only
# have to hold at login time.
#
# Also root in that slot (`ssh roman-root`) and on Roman's laptop
# computer-a (`ssh computer-a`), the access his Agave has (Dave, D69).
{ config, lib, ... }:
let
  agent = "roman";
  net = import ../../home-networks { inherit lib; };
  readVar = p: lib.trim (builtins.readFile "${config.clan.core.settings.directory}/vars/${p}/value");
  routers = map (r: {
    inherit (r) name;
    address = r.ztIpv4;
    port = r.pqSsh.port;
    user = "root";
    hostKey = net.pqHostKeys.${r.name} or null;
  }) (lib.filter (r: r ? pqSsh) net.routers);
  # nas over zt-eu, som's only route to it (nothing to the old zt "home"
  # net); its zt-eu ULA from clan's var, stable with its node id. Once
  # Roman's container slot on nas is live (../nas/container-slots.nix), `ssh nas`
  # lands there instead: the slot's casa ULA (routed over zt-eu via the
  # casa router) and its own host key.
  romanSlot = import ../nas/container-slots-data.nix;
  nas =
    if romanSlot.live then
      {
        name = "nas";
        address = romanSlot.ipv6;
        port = 22;
        user = agent;
        hostKey = readVar "per-machine/nas/roman-slot-ssh-host/ssh_host_ed25519_key.pub";
      }
    else
      {
        name = "nas";
        address = readVar "shared/zerotier-ip-nas-zt-eu/ip";
        port = 22;
        user = agent;
        hostKey = readVar "per-machine/nas/openssh/ssh.id_ed25519.pub";
      };
  # Root in that slot (Dave, D69: as Roman's Agave has): `ssh roman-root`,
  # the same address and host key; the slot's root keys come from nas
  # (../nas/container-slots.nix `rootKeys`).
  slotRoot = lib.optional romanSlot.live (
    nas
    // {
      name = "roman-root";
      user = "root";
    }
  );
  # Roman's laptop computer-a (his own fleet, run by his Agave), root as
  # his Agave has it (Dave, D69): `ssh computer-a`. Its zt-eu ULA (RFC
  # 4193 form: network id + 9993 + node id, stable with the node id that
  # ../../modules/flake-parts/nixosConfigurations.nix admits) and its host
  # key (../../modules/nixos/users/roman-keys.nix). His fleet authorizes
  # this agent's key for root there.
  laptop =
    let
      nw = readVar "shared/zerotier-network-zt-eu/network-id";
      node = "49278f6f8c";
      s = lib.substring;
    in
    {
      name = "computer-a";
      address = "fd${s 0 2 nw}:${s 2 4 nw}:${s 6 4 nw}:${s 10 4 nw}:${s 14 2 nw}99:93${s 0 2 node}:${s 2 4 node}:${s 6 4 node}";
      port = 22;
      user = "root";
      hostKey = (import ../../modules/nixos/users/roman-keys.nix).computer-a-host;
    };
  hosts = routers ++ [ nas ] ++ slotRoot ++ [ laptop ];
  # known_hosts form: the bare address on 22, [address]:port otherwise.
  knownName = h: if h.port == 22 then h.address else "[${h.address}]:${toString h.port}";
in
{
  # roman is a noLan user (./hermes-agents-data.nix): each host's zt-eu
  # address, on its ssh port only.
  hyper.ztEuLanGuard.noLan.allow.${agent} = lib.unique (
    map (h: {
      inherit (h) address;
      ports = [ h.port ];
    }) hosts
  );

  programs.ssh.knownHosts = lib.listToAttrs (
    lib.concatMap (
      h:
      lib.optional (h.hostKey != null) (
        lib.nameValuePair "${h.name}-pq" {
          hostNames = [ (knownName h) ];
          publicKey = h.hostKey;
        }
      )
    ) hosts
  );

  programs.ssh.extraConfig = lib.concatMapStrings (h: ''
    Match localuser ${agent} host ${h.name},${h.address}
      HostName ${h.address}
      Port ${toString h.port}
      User ${h.user}
      IdentityFile ${config.services.hyperhermes.agents.${agent}.sshKeyFile}
      IdentitiesOnly yes
      StrictHostKeyChecking yes
      UserKnownHostsFile /dev/null
      KexAlgorithms mlkem768x25519-sha256,sntrup761x25519-sha512@openssh.com
      HostKeyAlgorithms ssh-ed25519
  '') hosts;
}
