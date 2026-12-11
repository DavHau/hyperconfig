/*
  The geninf-space: an agent's place for generational-infrastructure's
  work: its own clan (gi-infra: the repository on git.geninf.io, its
  machines and its vars), agave's clan (agave-infra), and every
  repository of the org on git.geninf.io (agave, agave-*, gi-website,
  tranquil-pds, ...) and gi's on git.clan.lol. Nothing of this clan's:
  ./default.nix has what every space leaves out.

  It replaced the gi-infra and agave spaces (2026-11-11; ./README.md,
  History): gi-infra's registry slot, ids and keys under the new name,
  agave's root key as a second credential, both homes merged.

  Identities (shared clan vars, vars/shared/space-geninf-space-*: one
  value each that every machine of the space (./registry.nix: som, amy)
  decrypts, so each copy has the same keys and permissions; no prompts;
  Dave adds each public value where it opens something, ./README.md has
  the steps). They were som's per-machine vars until 2026-11-17, moved
  unchanged (`clan vars get` som's, `clan vars set` the shared one,
  `clan vars fix`): never regenerate them, they are registered elsewhere.
  Only the guest's ssh host key stays per machine (./default.nix).
    space-geninf-space-root-ssh        root on gi-infra's machines;
                                       credential `root-ssh`, the guest's
                                       default identity for every host but
                                       the forges, and its default age
                                       identity (AGE_KEYFILE).
    space-geninf-space-root-ssh-agave  root on agave-infra's machines (in
                                       agave-infra's clan.nix `adminKeys`
                                       as davhau-agave-space); credential
                                       `root-ssh-agave`, ssh's first
                                       identity for agave-infra's hosts
                                       (agaveHosts below). Was the agave
                                       space's root key; to be dropped once
                                       agave-infra lists root-ssh instead.
    space-geninf-space-git-geninf      git on git.geninf.io (davhau-gi-bot's
                                       key); credential `git-geninf`.
    space-geninf-space-git-clan-lol    git on git.clan.lol (davhau-clan-bot's
                                       key); credential `git-clan-lol`.
    space-geninf-space-zero-age        decrypts project-zero's vars
                                       (zero/project-zero on git.geninf.io,
                                       ~/project-zero): an `agents` key in
                                       its clan.nix (age recipient only, no
                                       root ssh there, which `agents` also
                                       grants: never used as ssh identity
                                       here); credential `zero-age`, the
                                       AGE_KEYFILE of ~/project-zero/.env.
  API tokens (prompted clan vars, entered by Dave) of the bot accounts the
  ssh keys belong to, for PRs with `tea` (./forges.nix) and the org's
  repository list (space.orgCheckouts, ./guest.nix):
    space-geninf-space-token-geninf    davhau-gi-bot on git.geninf.io;
                                       credential `token-geninf`.
    space-geninf-space-token-clan-lol  davhau-clan-bot on git.clan.lol;
                                       credential `token-clan-lol`.
    space-geninf-space-token-ci        davhau-gi-bot's nixbot API token
                                       (`bnix_...`) on https://ci.geninf.io
                                       (made at /settings after the Gitea
                                       login); credential `token-ci`, for
                                       `nbo` (below). Only while
                                       hyper.geninfSpace.ciToken is
                                       on (off until Dave has set it: clan's
                                       deploy runs every missing generator
                                       and would stop at its prompt).
  One key per forge, not one for both: the two Gitea instances are run by
  different groups and each key is registered on one account there, so
  either can be revoked or rotated without touching the other, and a key
  showing up in one forge's logs says which.

  The clans' vars (clan's age store) decrypt with an ssh-ed25519 key: age
  takes it as recipient and its private key as identity, and agave-infra's
  clan.nix appends every plain ssh-ed25519 key of `adminKeys` to its age
  recipients. AGE_KEYFILE (read by clan before ~/.config/age/identities)
  and SOPS_AGE_SSH_PRIVATE_KEY_FILE point at root-ssh; for agave-infra's
  vars while it lists only the agave key:

    cd ~/agave-infra && AGE_KEYFILE=/run/geninf-space/secrets/root-ssh-agave clan vars ...

  No TPM identity is made, but the TPM stays bound in (`tpm`, as the
  gi-infra space had it): an `age-plugin-tpm` identity needs AGE_KEYFILE
  unset. Such an identity is sealed to one host's TPM: one made on
  som opens nothing on amy, so gi-infra's vars encrypted to it don't
  decrypt in amy's copy until amy's own identity is a recipient there too. The keys are clan vars of this clan, readable by whoever
  decrypts this clan's vars (infra-space, Dave), which Dave chose.

  Host keys pinned: the forges' published keys (./forge-host-keys.nix);
  gi-infra's machines by gi-infra's sshd CA (its `openssh-ca` var) for
  their `<machine>.personal.computer` names; agave-infra's machines by
  their `openssh` vars (agave-infra: vars/per-machine/<m>/openssh/
  ssh.id_ed25519.pub, never regenerated) for the addresses of its
  modules/hosts.nix, which its deploy.targetHost uses (agave-infra has
  no sshd CA). Other machines reached by IP: first contact asks, or the
  agent's ~/.ssh/known_hosts (persisted) has them.
*/
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  name = "geninf-space";
  gen = "space-${name}";
  cfg = config.hyper.spaces.${name};
  vars = config.clan.core.vars.generators;
  containerUnit = "container@${name}.service";
  secretsDir = "/run/${name}/secrets";

  sshKey = comment: {
    share = true;
    files.id_ed25519.restartUnits = [ containerUnit ];
    files."id_ed25519.pub".secret = false;
    runtimeInputs = [ pkgs.openssh ];
    script = ''
      ssh-keygen -q -t ed25519 -N "" -C ${lib.escapeShellArg comment} -f "$out"/id_ed25519
    '';
  };
  token = description: {
    share = true;
    prompts.token = {
      type = "hidden";
      persist = true;
      inherit description;
    };
    files.token.restartUnits = [ containerUnit ];
  };

  forges = import ./forge-host-keys.nix;
  # gi-infra's sshd CA (gi-infra: vars/shared/openssh-ca/id_ed25519.pub)
  # and the domain its host certificates name (clan.nix meta.domain).
  giCertAuthority = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEnYZY9mXckSBVf7TNA/xAtLb7cZs2rTuCz1hHO5gbwp";
  giDomain = "personal.computer";

  # agave-infra's machines: modules/hosts.nix addresses, host keys from
  # vars/per-machine/<m>/openssh/ssh.id_ed25519.pub/value.
  agaveHosts = {
    agave-app-01 = {
      addresses = [
        "2.31.31.53"
        "2a01:4f8:c016:ffa8::1"
      ];
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILVTtm4HbXpnm0RCFVZ1IKqwNam9O+e8IWKSB+JzP9mU";
    };
    agave-hosted-01 = {
      addresses = [
        "2.31.36.156"
        "2a01:4f8:c016:21f4::1"
      ];
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMzXTaQ2ESDw2Wp50besIsfxhZA2SCEfA2cfgK4FgMM";
    };
    agave-pds-01 = {
      addresses = [
        "77.42.127.137"
        "2a01:4f9:c015:2ce5::1"
      ];
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJ5b2TUKXJeSURsdK8ZW9FQItDZEKYqfuh82Dvz39uOu";
    };
  };
  agaveHostPatterns = lib.concatStringsSep " " (
    lib.concatLists (lib.mapAttrsToList (m: h: [ m ] ++ h.addresses) agaveHosts)
  );

  # nixbot's CLI for the org's CI. Private repositories (agave) answer an
  # anonymous request with 404, and nbo's token_command is only run after
  # a 401/403, so the token goes in as NIXBOT_TOKEN on every call, read
  # from the credential at each start (never written anywhere else);
  # without the credential nbo reads anonymously (public repositories).
  ciUrl = "https://ci.geninf.io";
  nbo = pkgs.symlinkJoin {
    name = "nbo-${name}";
    paths = [ inputs.nixbot.packages.${pkgs.stdenv.hostPlatform.system}.nixbot-cli ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/nbo \
        --set-default NIXBOT_URL ${ciUrl} \
        --run 'if [ -z "''${NIXBOT_TOKEN:-}" ] && [ -r ${secretsDir}/token-ci ]; then IFS= read -r NIXBOT_TOKEN < ${secretsDir}/token-ci || true; export NIXBOT_TOKEN; fi'
    '';
  };
in
{
  options.hyper.geninfSpace.ciToken = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = "Give the space davhau-gi-bot's nixbot API token (generator ${gen}-token-ci, credential `token-ci`). Turn on together with setting the var: a declared, unset prompted var stops every `clan machines update`.";
  };

  config = {
    clan.core.vars.generators = lib.mkIf cfg.enable {
      "${gen}-root-ssh" = sshKey "${name} (root on gi-infra)";
      "${gen}-root-ssh-agave" = sshKey "${name} (root on agave-infra)";
      "${gen}-git-geninf" = sshKey "${name} (git.geninf.io)";
      "${gen}-git-clan-lol" = sshKey "${name} (git.clan.lol)";
      "${gen}-zero-age" = sshKey "${name} (project-zero agent)";
      # API tokens of the forge bot accounts (PRs: open, comment, merge),
      # entered by Dave: `clan vars generate <machine> --generator <name>`.
      "${gen}-token-geninf" =
        token "git.geninf.io API token of davhau-gi-bot (write:repository, write:issue, read:user)";
      "${gen}-token-clan-lol" =
        token "git.clan.lol API token of davhau-clan-bot (write:repository, write:issue, read:user)";
      "${gen}-token-ci" = lib.mkIf config.hyper.geninfSpace.ciToken (
        token "nixbot API token (bnix_...) of davhau-gi-bot on ci.geninf.io, created at https://ci.geninf.io/settings"
      );
    };

    # Its own definitions not under its `enable` (that would recurse);
    # inert while the space is off.
    hyper.spaces.${name} = {
      # for an age identity of gi-infra's vars sealed to this host (above)
      tpm = true;
      # The USB socket Dave picked per machine (hardware projects:
      # flashing, tinkering, KVM devices): its USB 3 port and its USB 2
      # twin (firmware peers). Everything on them goes into the guest,
      # keyboards and mice included (./usb-ports.nix).
      usbPorts =
        {
          som = [
            "0000:0a:00.0/usb2/2-2"
            "0000:0a:00.0/usb1/1-1"
          ];
          # amy's USB-C socket Dave picked (an Ethernet dongle in it at
          # first): USB 3 port 8-1 and its USB 2 twin 7-1.
          amy = [
            "0000:c3:00.4/usb8/8-1"
            "0000:c3:00.4/usb7/7-1"
          ];
        }
        .${config.clan.core.settings.machine.name} or [ ];
      credentials = {
        root-ssh = vars."${gen}-root-ssh".files.id_ed25519.path;
        root-ssh-agave = vars."${gen}-root-ssh-agave".files.id_ed25519.path;
        git-geninf = vars."${gen}-git-geninf".files.id_ed25519.path;
        git-clan-lol = vars."${gen}-git-clan-lol".files.id_ed25519.path;
        zero-age = vars."${gen}-zero-age".files.id_ed25519.path;
        token-geninf = vars."${gen}-token-geninf".files.token.path;
        token-clan-lol = vars."${gen}-token-clan-lol".files.token.path;
      }
      // lib.optionalAttrs config.hyper.geninfSpace.ciToken {
        token-ci = vars."${gen}-token-ci".files.token.path;
      };
      guestModules = [
        {
          programs.ssh.knownHosts =
            forges
            // {
              gi-infra-ca = {
                certAuthority = true;
                hostNames = [ "*.${giDomain}" ];
                publicKey = giCertAuthority;
              };
            }
            // lib.mapAttrs (m: h: {
              hostNames = [ m ] ++ h.addresses;
              inherit (h) publicKey;
            }) agaveHosts;
          # The clans' vars: root-ssh as age identity (above).
          environment.variables = {
            AGE_KEYFILE = "${secretsDir}/root-ssh";
            SOPS_AGE_SSH_PRIVATE_KEY_FILE = "${secretsDir}/root-ssh";
          };
          programs.ssh.extraConfig = ''
            Host git.geninf.io
              User gitea
              IdentityFile ${secretsDir}/git-geninf
              IdentitiesOnly yes

            Host git.clan.lol
              User gitea
              IdentityFile ${secretsDir}/git-clan-lol
              IdentitiesOnly yes

            # agave-infra's machines: its admin key first (IdentityFile
            # accumulates, root-ssh below is tried next)
            Host ${agaveHostPatterns}
              IdentityFile ${secretsDir}/root-ssh-agave

            # gi-infra's machines and the rest (`clan machines update`
            # goes to root@<address>)
            Host * !git.geninf.io !git.clan.lol
              IdentityFile ${secretsDir}/root-ssh
              IdentitiesOnly yes
          '';
          # gi-infra's flake fetches these over https; ../git.nix has the
          # same rewrite for Dave's own key.
          programs.git.config.url."ssh://gitea@git.geninf.io/generational-infrastructure/agave".insteadOf =
            "https://git.geninf.io/generational-infrastructure/agave";
          # PRs: `tea` (./forges.nix)
          space.forges = {
            "git.geninf.io" = {
              user = "davhau-gi-bot";
              credential = "token-geninf";
            };
            "git.clan.lol" = {
              user = "davhau-clan-bot";
              credential = "token-clan-lol";
            };
          };
          space.defaultForge = "git.geninf.io";
          # CI logs on ci.geninf.io: `nbo` (above; the forge-prs skill)
          environment.systemPackages = [ nbo ];
          environment.variables.NIXBOT_URL = ciUrl;
          # Every repository of the org the bot sees, new ones included
          # (./guest.nix).
          space.orgCheckouts."git.geninf.io" = {
            org = "generational-infrastructure";
            credential = "token-geninf";
          };
        }
      ];
    };
  };
}
