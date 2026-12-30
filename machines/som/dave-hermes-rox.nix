# dave-hermes: full access to Dave's Sigma ROX cycling computer on som's USB
# (Dave, 2026-12-27). It runs Android and offers MTP (rides, maps) and adb;
# both are plain libusb, so read and write on the device node is all it takes.
#
# Matched by the names the device reports: its USB ids (18d1:4ee2) are
# Google's, shared by many phones. adb also asks once on the device's own
# screen whether to trust the agent's key.
{ config, pkgs, ... }:
let
  uid = toString config.users.users.dave-hermes.uid;
  rule = pkgs.writeTextDir "lib/udev/rules.d/72-sigma-rox.rules" ''
    # An ACL, because udev ignores an OWNER that is no system user. The tags
    # go (before 73-seat-late.rules): systemd's uaccess would reset the ACL
    # to the user of the active seat at every event and login.
    ACTION!="remove", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{manufacturer}=="Sigma", ATTR{product}=="ROX*", TAG-="uaccess", TAG-="xaccess-debug-appliance", TAG-="seat", RUN+="${pkgs.acl}/bin/setfacl -m u:${uid}:rw $env{DEVNAME}"
    # The same device in U-Boot's fastboot mode, where it reports other names.
    ACTION!="remove", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="0525", ATTR{idProduct}=="a4a5", ATTR{manufacturer}=="SIGMA", TAG-="uaccess", TAG-="xaccess-debug-appliance", TAG-="seat", RUN+="${pkgs.acl}/bin/setfacl -m u:${uid}:rw $env{DEVNAME}"
  '';
in
{
  services.udev.packages = [ rule ];
  services.hyperhermes.agents.dave-hermes.extraPackages = [
    pkgs.android-tools
    pkgs.libmtp # mtp-detect, mtp-files, mtp-getfile, mtp-sendfile
  ];
}
