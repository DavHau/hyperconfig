# iodine DNS-tunnel server for ns.bruch-bu.de on 192.168.123.1/24, with IP forwarding.
# Password from the clan vars generator in ../iodine-password.nix.
{pkgs, config, ...}: {
  imports = [../iodine-password.nix];
  services.iodine.server = {
    enable = true;
    ip = "192.168.123.1/24";
    domain = "ns.bruch-bu.de";
    extraConfig = "-c";
    passwordFile = config.clan.core.vars.generators.iodine-password.files.password.path;
  };
  boot.kernel.sysctl = {
    "net.ipv4.ip_forward" = 1;
    "net.ipv6.ip_forward" = 1;
  };
  networking.firewall.allowedUDPPorts = [53];
}
