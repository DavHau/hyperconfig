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
  hosts = routers ++ [ nas ];
  # known_hosts form: the bare address on 22, [address]:port otherwise.
  knownName = h: if h.port == 22 then h.address else "[${h.address}]:${toString h.port}";
in
{
  # roman is a noLan user (./hermes-agents-data.nix): each host's zt-eu
  # address, on its ssh port only.
  hyper.ztEuLanGuard.noLan.allow.${agent} = map (h: {
    inherit (h) address;
    ports = [ h.port ];
  }) hosts;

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
