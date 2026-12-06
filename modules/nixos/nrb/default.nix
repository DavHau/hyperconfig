# `nrb` command, the Python script ./nrb.py.
{config, lib, pkgs, ...}:
let
  nrb = pkgs.writers.writePython3Bin "nrb" {} ./nrb.py;
in
{
  environment.systemPackages = [nrb];
}
