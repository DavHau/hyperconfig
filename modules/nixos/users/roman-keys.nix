# Roman's ssh public keys (other than clan vars), the one registry for them.
# nas's roman account (machines/nas/roman-agent-ssh.nix) imports these.
{
  # Roman's hosted Agave instance: its tenant user's own key, made inside
  # the instance (~/.ssh/id_nas there); only this public key left it.
  # Roman's laptop computer-a: its ssh host key (pinned on amy for `roman-laptop`).
  computer-a-host = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAThvjjAjRhmlOb7GGhsZ0FJwwITESQyLCarie12nzFT";
  agave = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEUiTaSZ65UJd8psPuvA/AqkYYnCf3krEnN2AMMZu9Y3 roman-agave-i18-nas";
}
