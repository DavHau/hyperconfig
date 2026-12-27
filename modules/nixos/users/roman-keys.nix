# Roman's ssh public keys (other than clan vars), the one registry for them.
# nas's roman account (machines/nas/roman-agent-ssh.nix) imports these.
let
  # The public halves of his self-hosted Agave's own keys (space
  # agave-roman on som, docs/roman-agave-move.md), null before
  # `clan vars generate som` made them.
  selfHosted =
    var:
    let
      f = ../../../vars/per-machine/som + "/space-agave-roman-${var}/id_ed25519.pub/value";
    in
    if builtins.pathExists f then builtins.replaceStrings [ "\n" ] [ "" ] (builtins.readFile f) else null;
in
{
  # Roman's self-hosted Agave: root on his computers, site routers and HA
  # Pis (tenant), roman in his nas slot (nas). Fresh keys, not the hosted
  # instance's below.
  agave-roman-tenant = selfHosted "tenant-ssh";
  agave-roman-nas = selfHosted "key-nas";
  # Roman's laptop computer-a: its ssh host key (pinned on amy for
  # `roman-laptop`, on som for roman's `ssh computer-a`).
  computer-a-host = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAThvjjAjRhmlOb7GGhsZ0FJwwITESQyLCarie12nzFT";
  # Roman's hosted Agave instance: its tenant user's own key, made inside
  # the instance (~/.ssh/id_nas there); only this public key left it.
  agave = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEUiTaSZ65UJd8psPuvA/AqkYYnCf3krEnN2AMMZu9Y3 roman-agave-i18-nas";
  # The same tenant's main key (~/.ssh/id_ed25519 there; root on his own
  # computers through Agave's tunnels): also root in the SSH add-on of his
  # Home Assistants (../../../home-assistant/hosts.nix) and on his site
  # routers' PQ listener (../../flake-parts/apps.site-routers-apply.nix),
  # as his hermes agent roman is (Dave, D69: equal access).
  agave-tenant = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFCbqKlEdWnSdGjan2yusGcHVo62Cd8iPcFxRW+D/7B9 t-infra@roman.hosted.agave.technology";
}
