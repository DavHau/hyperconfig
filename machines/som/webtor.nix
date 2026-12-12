# Webtor (torrent streaming, ../../modules/nixos/webtor): LAN and agents
# on :3340, people at https://webtor.davhau.com/ behind pocket-id. The
# library (/pgdata, /storage) is backed up, the download cache is not.
{
  imports = [ ../../modules/nixos/webtor ];

  hyper.webtor = {
    enable = true;
    publicHost = "webtor.davhau.com";
    stateDataset = "zroot/root/webtor";
    dataDataset = "zroot/root/nobackup/webtor-data";
    dataQuota = "200G";
    agents = builtins.attrNames (import ./hermes-agents-data.nix);
  };
}
