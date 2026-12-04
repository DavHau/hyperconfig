# roman's root ssh to Roman's two site routers (../../home-networks/sites.nix
# `pqSsh`: router-waldkirch at casa, router-tossa at playa), through their
# post-quantum dropbear on port 2222 (../../pkgs/dropbear-pq), never the
# stock one on 22: `ssh router-waldkirch`, `ssh router-tossa`. Its own key
# (clan var hermes-agent-ssh-roman) is authorized there by
# ../../modules/flake-parts/apps.site-routers-apply.nix.
#
# Downgrade-proof from both ends: this client offers only the PQ hybrids
# (a server or a man in the middle offering anything else fails the
# handshake), the server has nothing else compiled in, and the host keys
# are pinned (../../home-networks/pq-host-keys.nix; a router not pinned
# yet is refused). Only the key exchange needs to be PQ against
# store-now-decrypt-later; the ed25519 signatures (host and user key) only
# have to hold at login time.
{ config, lib, ... }:
let
  agent = "roman";
  net = import ../../home-networks { inherit lib; };
  routers = lib.filter (r: r ? pqSsh) net.routers;
in
{
  # roman is a noLan user (./hermes-agents-data.nix): the routers' zt-eu
  # IPv4, on the PQ port only.
  hyper.ztEuLanGuard.noLan.allow.${agent} = map (r: {
    address = r.ztIpv4;
    ports = [ r.pqSsh.port ];
  }) routers;

  programs.ssh.knownHosts = lib.listToAttrs (
    lib.concatMap (
      r:
      lib.optional (net.pqHostKeys ? ${r.name}) (
        lib.nameValuePair "${r.name}-pq" {
          hostNames = [ "[${r.ztIpv4}]:${toString r.pqSsh.port}" ];
          publicKey = net.pqHostKeys.${r.name};
        }
      )
    ) routers
  );

  programs.ssh.extraConfig = lib.concatMapStrings (r: ''
    Match localuser ${agent} host ${r.name}
      HostName ${r.ztIpv4}
      Port ${toString r.pqSsh.port}
      User root
      IdentityFile ${config.services.hyperhermes.agents.${agent}.sshKeyFile}
      IdentitiesOnly yes
      StrictHostKeyChecking yes
      UserKnownHostsFile /dev/null
      KexAlgorithms mlkem768x25519-sha256,sntrup761x25519-sha512@openssh.com
      HostKeyAlgorithms ssh-ed25519
  '') routers;
}
