# The public design editor (../../modules/nixos/hycanvas) at
# https://canvas.davhau.com/, deliberately without a login.
{
  imports = [ ../../modules/nixos/hycanvas ];

  hyper.hycanvas = {
    enable = true;
    host = "canvas.davhau.com";
    dataset = "zroot/root/hycanvas";
    pgDataset = "zroot/root/hycanvas-pg";
    dumpDataset = "zroot/root/hycanvas-dump";
  };
}
