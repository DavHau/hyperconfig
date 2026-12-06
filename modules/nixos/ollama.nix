# Ollama LLM server using the Vulkan build.
#
# On Dave's desktops (amy, som; vit turns it off). Its API on
# 127.0.0.1:11434 has no auth: whoever dials it can pull models (ollama
# fetches the URL), delete them and load the GPU. On a multi-tenant host
# set `hyper.ollama.allowedUsers`: an nftables output gate then resets
# every other uid's connection to that port on loopback (root always
# passes). Test: ./ollama-test.nix.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.ollama;
  uidOf =
    name:
    let
      u = config.users.users.${name}.uid;
    in
    if u == null then throw "hyper.ollama.allowedUsers: ${name} has no pinned uid" else toString u;
  uids = lib.concatStringsSep ", " (lib.unique ([ "0" ] ++ map uidOf cfg.allowedUsers));
  port = toString config.services.ollama.port;
in
{
  options.hyper.ollama.allowedUsers = lib.mkOption {
    type = lib.types.nullOr (lib.types.listOf lib.types.str);
    default = null;
    example = [ "dave" ];
    description = ''
      Accounts (with pinned uids) that may open connections to ollama's
      API port on loopback, besides root; null leaves it open to every
      local uid.
    '';
  };

  config = lib.mkMerge [
    {
      services.ollama.enable = true;
      services.ollama.package = pkgs.ollama-vulkan;
    }
    (lib.mkIf (config.services.ollama.enable && cfg.allowedUsers != null) {
      networking.nftables.enable = true;
      networking.nftables.tables.ollama-gate = {
        family = "inet";
        content = ''
          chain output {
            type filter hook output priority filter; policy accept;
            ip daddr 127.0.0.0/8 tcp dport ${port} meta skuid != { ${uids} } reject with tcp reset
            ip6 daddr ::1 tcp dport ${port} meta skuid != { ${uids} } reject with tcp reset
          }
        '';
      };
    })
  ];
}
