# Static /etc/hosts entries for home-network hosts and routers.
{
  networking.extraHosts =
    # home
    ''
      192.168.194.1   dave
      192.168.194.3   manu-macbook
      192.168.194.2   nas
      10.241.225.42   manu-nas
      192.168.194.10  router-tossa tossa
      192.168.192.1   introducer
      192.168.194.20  router-waldkirch waldkirch
    '';
}
