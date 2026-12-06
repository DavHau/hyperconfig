# sshuttle server side: installs python3, which sshuttle needs on the remote.
{pkgs, ...}: {
  environment.systemPackages = (with pkgs; [
    python3
  ]);
}
