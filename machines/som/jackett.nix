# Jackett (../../modules/nixos/jackett): Torznab feeds for Webtor's add-on
# search and the LAN on :9117, the UI at https://jackett.davhau.com/
# behind pocket-id; its searches leave through the torrent clients' VPN
# tunnel (hyper.mullvadEgress.torrent: ProtonVPN, or Mullvad's crawler
# tunnel while that is off), never from som's or the home address.
{
  imports = [ ../../modules/nixos/jackett ];

  hyper.jackett = {
    enable = true;
    publicHost = "jackett.davhau.com";
  };
}
