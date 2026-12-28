# Battery-only behaviour, battery health metrics and charge limit. Compose
# next to ./dave.nix on laptops.
{ ... }:
{
  imports = [
    ./low-battery-power-off.nix
    ./cpu-powersave-cap.nix
    ./laptop-health
    ./charge-limit
  ];
}
