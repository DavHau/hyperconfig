# Webtor (torrent streaming, ../../modules/nixos/webtor): LAN and agents
# on :3340 (API), people at https://webtor.davhau.com/ behind pocket-id,
# Nuvio/Stremio through the token-protected add-on. The
# library (/pgdata, /storage) is backed up, the download cache is not.
# Comet (../../modules/nixos/comet): the same bitmagnet as a LAN add-on
# answering torrent streams the TV's own engine plays (docs/nuvio-tv.md).
# subtitle-ai (../../modules/nixos/subtitle-ai): Thai subtitles for both,
# translated on the fly from the English OpenSubtitles file.
{ config, ... }:
{
  imports = [
    ../../modules/nixos/webtor
    ../../modules/nixos/comet
    ../../modules/nixos/subtitle-ai
  ];

  hyper.comet.enable = true;
  hyper.subtitleAi.enable = true;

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
