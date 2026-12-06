# Roman's ssh public keys (other than clan vars), the one registry for them.
# nas's roman account (machines/nas/roman-agent-ssh.nix) imports these.
{
  # Roman's hosted Agave instance: its tenant user's own key, made inside
  # the instance (~/.ssh/id_nas there); only this public key left it.
  agave = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEUiTaSZ65UJd8psPuvA/AqkYYnCf3krEnN2AMMZu9Y3 roman-agave-i18-nas";
}
