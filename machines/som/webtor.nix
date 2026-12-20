# Webtor (torrent streaming, ../../modules/nixos/webtor): LAN and agents
# on :3340 (API), people at https://webtor.davhau.com/ behind pocket-id,
# Nuvio/Stremio through the token-protected add-on. The
# library (/pgdata, /storage) is backed up, the download cache is not.
# Comet (../../modules/nixos/comet): the same bitmagnet as a LAN add-on
# answering torrent streams the TV's own engine plays (docs/nuvio-tv.md).
# subtitle-ai (../../modules/nixos/subtitle-ai): Thai subtitles for both,
# translated on the fly from the English OpenSubtitles file.
# AI dubbing (../../modules/nixos/dubbing, docs/ai-dubbing.md): the "Dub
# (AI)" button and https://webtor.davhau.com/dub/, the GPU stages on vit.
# One add-on per person (../../modules/nixos/nuvio-addon): the short link
# https://tv.davhau.com/<code> and the setup page webtor.davhau.com/setup/.
{ config, ... }:
{
  imports = [
    ../../modules/nixos/webtor
    ../../modules/nixos/comet
    ../../modules/nixos/subtitle-ai
    ../../modules/nixos/dubbing
    ../../modules/nixos/nuvio-addon
  ];

  hyper.dubbing.enable = true;
  hyper.nuvioAddon.enable = true;

  hyper.comet.enable = true;
  hyper.subtitleAi.enable = true;

  hyper.webtor = {
    enable = true;
    publicHost = "webtor.davhau.com";
    stateDataset = "zroot/root/webtor";
    # state only (config, caches): the vault's films moved to bam on
    # 2026-12-15 (vaultRemote below; docs/webtor-vault-storage.md).
    # Never below the dataset's live use: the storage unit's
    # `zfs set quota` fails then and Webtor does not start.
    stateQuota = "20G";
    dataDataset = "zroot/root/nobackup/webtor-data";
    # the database apart from /storage: a full vault can't stop it
    pgDataset = "zroot/root/webtor-pg";
    # the vault's films live on bam (vault/webtor over the vault NFS
    # export; docs/webtor-vault-storage.md), cut over 2026-12-15
    vaultRemote.enable = true;
    # content-transcoder's video encodes (4K -> 1080p) on the iGPU (Radeon
    # 610M, VCN): 4K HEVC 10-bit -> 1080p H.264 at 3.4x realtime and ~10%
    # of one core, against 6.3x at ~17 cores in software (2026-12-20).
    # Nothing else uses the node; it stays shared.
    vaapiDevice = "/dev/dri/renderD128";
    dataQuota = "200G";
    # bitmagnet's and Jackett's Torznab (their LAN fronts on this host's
    # loopback) as the add-on's and Discover's search
    # (docs/stremio-webtor.md). Jackett's aggregate feed `all` by title
    # (its sites ignore IMDb ids: 2 results by id where the title found
    # 149); `wait` caps how long its fan-out holds up the stream list.
    torznab = {
      indexers.bitmagnet = "http://127.0.0.1:${toString config.hyper.bitmagnet.port}/torznab/api";
      indexers.jackett = {
        url = "http://127.0.0.1:${toString config.hyper.jackett.port}/api/v2.0/indexers/all/results/torznab/api";
        apiKeyFile = config.clan.core.vars.generators.jackett-api.files.key.path;
        caps = {
          server = "Jackett";
          searchParams = [ "q" ];
          movieParams = [ "q" ];
          tvParams = [ "q" "season" "ep" ];
          categories = [ 2000 5000 ];
        };
      };
      # a list waits 3 s per indexer; a slower search runs on for 30 s and
      # its answer serves the next lists (web-ui-latency.patch)
      timeout = "30s";
      wait = "3s";
      loopbackPorts = [ config.hyper.bitmagnet.port config.hyper.jackett.port ];
    };
    # the add-on's "Webtor vault" rows: vault torrents' IMDb ids from
    # bitmagnet (its port is in loopbackPorts above)
    vaultCatalog.bitmagnetUrl = "http://127.0.0.1:${toString config.hyper.bitmagnet.port}/graphql";
    agents = builtins.attrNames (import ./hermes-agents-data.nix);
  };
}
