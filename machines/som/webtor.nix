# Webtor (torrent streaming, ../../modules/nixos/webtor): LAN and agents
# on :3340 (API), people at https://webtor.davhau.com/ behind pocket-id,
# Nuvio/Stremio through the token-protected add-on. The
# library (/pgdata, /storage) is backed up, the download cache is not.
{ config, ... }:
{
  imports = [ ../../modules/nixos/webtor ];

  hyper.webtor = {
    enable = true;
    publicHost = "webtor.davhau.com";
    stateDataset = "zroot/root/webtor";
    dataDataset = "zroot/root/nobackup/webtor-data";
    dataQuota = "200G";
    # bitmagnet's Torznab (its LAN front on this host's loopback) as the
    # add-on's and Discover's search (docs/stremio-webtor.md).
    torznab = {
      indexers.bitmagnet = "http://127.0.0.1:${toString config.hyper.bitmagnet.port}/torznab/api";
      loopbackPorts = [ config.hyper.bitmagnet.port ];
    };
    agents = builtins.attrNames (import ./hermes-agents-data.nix);
  };
}
