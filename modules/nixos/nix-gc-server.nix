# Store settings for small-disk servers (no local development, deployed
# from elsewhere): store optimisation; the free-space GC of ./fast-nix-gc
# keeps its fleet default (3/9 GiB), the scheduled GC comes via
# ./common.nix.
{
  nix.optimise.automatic = true;
}
