# NetworkManager OpenVPN plugin, for Proton VPN connections.
{pkgs, ...}: {
  networking.networkmanager.plugins = [ pkgs.networkmanager-openvpn ];
}
