# The public design editor (../../modules/nixos/hycanvas) at
# https://canvas.davhau.com/, deliberately without a login.
{ config, ... }:
{
  imports = [ ../../modules/nixos/hycanvas ];

  hyper.hycanvas = {
    enable = true;
    host = "canvas.davhau.com";
    dataset = "zroot/root/hycanvas";
    pgDataset = "zroot/root/hycanvas-pg";
    dumpDataset = "zroot/root/hycanvas-dump";
    # Claude for every guest, through som's TeamClaude as client `hycanvas`
    ai = {
      keyFile = config.clan.core.vars.generators.teamclaude-hycanvas.files.key.path;
      baseUrl = "https://teamclaude.davhau.com";
      model = "claude-opus-5-6";
    };
  };
  hyper.teamclaudeGateway.generatedClients = [ "hycanvas" ];
}
