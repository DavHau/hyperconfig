# Store settings for small-disk servers (no local development, deployed
# from elsewhere): store optimisation plus the free-space GC of
# ./fast-nix-gc (scheduled GC there too, via ./common.nix).
{
  nix.optimise.automatic = true;
  hyper.fastNixGc = {
    freeBelow = 2 * 1024 * 1024 * 1024;
    freeTarget = 6 * 1024 * 1024 * 1024;
  };
}
