# The self-hosted Agave instances (./default.nix), one entry per space of
# ../registry.nix. Data only; every option is described in ./default.nix.
# Off until `hyper.spaces.<name>.enable` on the space's machine.
{ lib }:
let
  publicVar = path: lib.trim (builtins.readFile (../../../../vars + "/${path}/value"));
in
{
  # Dave's (docs/agave.md): deploys this fleet beside Hermes
  # (../agave-fleet-deploy.nix). He signs in with dave.davhau.com on his
  # own PDS (machines/som/atproto-pds.nix); nobody else becomes a member.
  # No marketplace, VM host, registry, use reports, installer or dongle
  # updates: he decides what is installed (the module's defaults).
  agave-fleet = {
    host = "agave.davhau.com";
    fleetRole = true;
    settings = {
      name = "hyperconfig";
      signup = "allowlist";
      admins = [ "did:web:dave.davhau.com" ];
      defaultPds = "https://pds.davhau.com";
    };
  };

  # Roman's (docs/agave-roman.md), moved here from agave's hosted tier with
  # what it offered there. It deploys his own fleet, a repository that
  # exists only in this instance, with upstream's own tools.
  agave-roman = {
    host = "agave-roman.davhau.com";
    # started only once the hosted instance's state is imported
    awaitImport = true;
    memoryMax = "12G";
    # the keys of Dave's harnesses have no business in another person's
    providerKeys = false;
    inference = true;
    installer = true;
    sshKeys.nas = ".ssh/id_nas";
    tenantFiles = {
      # His account on his container slot on nas, through the slot's own
      # tunnel (the computer `roman`): the instance's egress address is not
      # fixed (Mullvad), so the slot admits this key from its localhost only
      # (machines/nas/roman-agent-ssh-keys.nix). The agent knows
      # `ssh nas` and `ssh -F ~/.ssh/nas_config nas`.
      ".ssh/config.d/nas".text = ''
        Host nas
          HostName localhost
          HostKeyAlias nas.bruch-bu.de
          User roman
          ProxyJump roman
          IdentityFile ~/.ssh/id_nas
          IdentitiesOnly yes
          KexAlgorithms mlkem768x25519-sha256,sntrup761x25519-sha512@openssh.com
          HostKeyAlgorithms ssh-ed25519
          StrictHostKeyChecking yes
          UserKnownHostsFile ~/.ssh/nas_known_hosts
          PasswordAuthentication no
          KbdInteractiveAuthentication no
          ForwardAgent no
      '';
      ".ssh/nas_config".text = ''
        Include ~/.ssh/config
      '';
      ".ssh/nas_known_hosts".text = ''
        nas.bruch-bu.de ${publicVar "per-machine/nas/roman-slot-ssh-host/ssh_host_ed25519_key.pub"}
      '';
    };
    settings = {
      name = "roman";
      signup = "invite";
      admins = [ "did:plc:ommfaluynkdlwvipjbehtrar" ];
      defaultPds = "https://pds.agave.technology";
      # what the hosted tier offers him today
      marketplace = "https://recipes.agave.technology";
      reportUses = true;
      vmHost.did = "did:web:vms.agave.technology";
      registry.did = "did:web:agave.technology";
      dongleUpdates = "auto";
      dongleScan = "on";
    };
  };
}
