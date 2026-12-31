# adb to people's phones, opened again by the phone itself after a restart
# (../../modules/nixos/phone-adb). Dave's is used by the infra agent.
{
  imports = [ ../../modules/nixos/phone-adb ];
  hyper.phoneAdb.instances.dave = {
    uid = 1244;
    host = "phone.davhau.com";
  };
}
