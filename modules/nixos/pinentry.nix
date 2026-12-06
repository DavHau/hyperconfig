# Curses pinentry (pinentry-curses).
{pkgs, ...}: {
  environment.systemPackages = [
    pkgs.pinentry-curses
  ];
}
