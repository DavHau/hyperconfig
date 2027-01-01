# adb to people's phones, opened again by the phone itself after a restart
# (../../modules/nixos/phone-adb). Dave's is used by the infra agent, Roman's
# by his own Agave (the space agave-roman) and nobody else's agent.
{
  imports = [ ../../modules/nixos/phone-adb ];
  hyper.phoneAdb.instances = {
    dave = {
      uid = 1244;
      host = "phone.davhau.com";
    };
    roman = {
      uid = 1245;
      host = "phone-roman.davhau.com";
      space = {
        name = "agave-roman";
        user = "t-infra";
      };
    };
  };
}
