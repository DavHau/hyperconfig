# The clients of ./default.nix: name -> where their calls come from and
# their limits. Each gets a token generator `zt-member-api-<name>`
# (./tokens.nix), shared by the controller and the machine the client
# calls from, and its members are named `<name>-<label>` in the controller.
{
  # Roman (Dave, 2026-12-11: may add arbitrary devices of his to zt-eu,
  # full members like any other). His Agave calls from his container slot
  # on nas (`ssh roman`, the token is the slot's system credential
  # `zt-member-api-token`, ../../../machines/nas/container-slots.nix);
  # casa's LAN is routed, not masqueraded, so edi sees the slot's address.
  roman = {
    sources = [ (import ../../../machines/nas/container-slots-data.nix).ipv4 ];
    maxMembers = 50;
    changesPerHour = 20;
  };
}
