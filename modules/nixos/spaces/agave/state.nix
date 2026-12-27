/*
  A self-hosted Agave instance's state, the guest's side (./default.nix):
  how it leaves, how it arrives, and the order of a key change.

  - `agave-export` (root): a tar of the instance on stdout: state.db as a
    consistent copy, the rest of /var/lib/agave but its certificates, the
    tunnel keys, the recipe cache and the tenant's home without the keys that
    are clan vars and without caches. Still a secret: the database holds
    sessions and signing keys. Agave keeps running. Nothing at all while the instance awaits its import. The
    nightly backup is this stream.
  - `agave-import` (root, ./import.sh): takes such a tar. With
    `space.agave.awaitImport` Agave's setup and server have a condition on
    its marker, /var/lib/agave-import/imported: before an import nothing of
    Agave runs, so no empty fleet or database is made that the real ones
    would collide with. Nor does it run, on any instance, while an import is
    half done (/var/lib/agave-import/moving). sshd and the front are up before that; the front's
    ports are closed.
  - `agave-rekey` (./rekey.sh): checks and changes which age identity opens
    a fleet's secrets.
  - `space.agave.keepPrevious`: a rotated tenant ssh key or age identity
    must not lock the tenant out of its own fleet, whose computers admit the
    old key and whose vars open to the old identity until its next deploy.
    agave-tenant-keys-keep saves the pair in place, before
    agave-tenant-keys writes the new one, to ~/.ssh/previous/ and
    ~/.config/sops/age/keys.txt (one of the places clan looks for more
    identities; the agent's ssh tries the previous key second). After the
    setup, agave-tenant-rekey re-encrypts to the new identity what clan does
    not manage and the agent reads with the current one alone. `agave-keys
    status` says which are in place, `agave-keys drop-previous` removes
    them; it refuses while the new identity does not open everything, or
    until told that the computers admit the new ssh key, and takes the old
    recipients off the files clan does not manage. Not on the instance with
    the fleet role: its vars are in another store (~/clan-secrets), which
    this fleet's admins re-encrypt, so nothing is kept there.
*/
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.space.agave;
  tenant = "t-infra";
  marker = "/var/lib/agave-import/imported";
  # systemd conditions of everything that touches the state
  stateReady = [ "!/var/lib/agave-import/moving" ] ++ lib.optional cfg.awaitImport marker;

  # The schemas this server opens, from its source: a newer database is
  # refused before anything is replaced.
  schemaGo = builtins.readFile "${inputs.agave}/internal/store/schema.go";
  constant =
    name:
    let
      m = builtins.match ".*\nconst ${name} = ([0-9]+)\n.*" schemaGo;
    in
    if m == null then
      throw "spaces/agave/state.nix: no `const ${name}` in agave's internal/store/schema.go any more"
    else
      lib.head m;

  # Where the instance's own private keys sit in the tenant's home.
  keyPaths = lib.attrNames (lib.filterAttrs (_: f: f.credential != null) cfg.tenantFiles);

  rekey = pkgs.writeShellApplication {
    name = "agave-rekey";
    runtimeInputs = [
      pkgs.age
      pkgs.coreutils
      pkgs.findutils
      pkgs.git
      pkgs.gnugrep
    ];
    text = builtins.readFile ./rekey.sh;
  };

  import' = pkgs.writeShellApplication {
    name = "agave-import";
    runtimeInputs = [
      config.systemd.package
      pkgs.bash
      pkgs.coreutils
      pkgs.findutils
      pkgs.gnugrep
      pkgs.gnutar
      pkgs.procps
      pkgs.sqlite
      pkgs.util-linux
      rekey
    ];
    runtimeEnv = {
      AGAVE_SCHEMA_MIN = constant "firstStep";
      AGAVE_SCHEMA_MAX = constant "schemaVersion";
      AGAVE_KEY_PATHS = lib.concatStringsSep " " keyPaths;
    };
    text = builtins.readFile ./import.sh;
  };

  export' = pkgs.writeShellApplication {
    name = "agave-export";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnutar
      pkgs.sqlite
      pkgs.util-linux
    ];
    text = ''
      [ "$(id -u)" = 0 ] || { echo "agave-export: run it as root" >&2; exit 1; }
      [ ! -e /var/lib/agave-import/moving ] ||
        { echo "agave-export: an import is half done" >&2; exit 1; }
      ${lib.optionalString cfg.awaitImport ''
        [ -e ${marker} ] || { echo "agave-export: nothing imported yet" >&2; exit 0; }
      ''}
      [ -e /var/lib/agave/state.db ] || { echo "agave-export: no state yet" >&2; exit 0; }
      work=$(mktemp -d /var/lib/agave-export.XXXXXX)
      trap 'rm -rf "$work"' EXIT
      chown agave:agave "$work"
      setpriv --reuid=agave --regid=agave --clear-groups --no-new-privs -- \
        sqlite3 -readonly -cmd '.timeout 60000' /var/lib/agave/state.db ".backup $work/agave-state-copy"
      # the copy of the database under its own name, then the live rest
      tar -c --sparse --numeric-owner --ignore-failed-read --warning=no-file-changed --warning=no-file-removed \
        --transform='s,^agave-state-copy$,var/lib/agave/state.db,' \
        --exclude='var/lib/agave/state.db' --exclude='var/lib/agave/state.db-*' \
        --exclude='var/lib/agave/.cache' --exclude='var/lib/agave/acme' --exclude='home/${tenant}/.cache' \
        ${lib.concatMapStringsSep " " (p: "--exclude=${lib.escapeShellArg "home/${tenant}/${p}"}") (
          keyPaths
          # a key's temporary file of an interrupted start (./guest.nix)
          ++ map (p: "${p}.??????") keyPaths
          ++ [
            ".ssh/previous"
            ".config/sops"
          ]
        )} \
        -C "$work" agave-state-copy \
        -C / var/lib/agave var/lib/agave-priv var/lib/agave-recipes home/${tenant} ||
        [ $? = 1 ]
      # one that began meanwhile took trees away
      [ ! -e /var/lib/agave-import/moving ] ||
        { echo "agave-export: an import began meanwhile" >&2; exit 1; }
    '';
  };

  keys = pkgs.writeShellApplication {
    name = "agave-keys";
    runtimeInputs = [
      pkgs.age
      pkgs.coreutils
      pkgs.openssh
      rekey
    ];
    text = ''
      # run as the tenant (root: `systemd-run --pipe --wait --uid=${tenant} agave-keys ...`)
      cd "$HOME"
      case "''${1:-status}" in
      status)
        echo "ssh:      $(ssh-keygen -y -f .ssh/id_ed25519)"
        for f in .ssh/previous/*; do
          [ ! -f "$f" ] || echo "previous: $(ssh-keygen -y -f "$f")"
        done
        echo "age:      $(age-keygen -y .config/age/identities)"
        [ ! -e .config/sops/age/keys.txt ] || age-keygen -y .config/sops/age/keys.txt | sed 's/^/previous: /'
        ;;
      drop-previous)
        if [ -d .ssh/previous ] && [ "''${2:-}" != --ssh-deployed ]; then
          echo "agave-keys: every computer must admit the new ssh key first (deploy them); then: agave-keys drop-previous --ssh-deployed" >&2
          exit 1
        fi
        agave-rekey check "$HOME/fleet" <.config/age/identities ||
          { echo "agave-keys: these still need the previous identity; re-encrypt them first" >&2; exit 1; }
        agave-rekey to "$(age-keygen -y .config/age/identities)"
        rm -rf .ssh/previous .ssh/config.d/previous-keys .config/sops/age/keys.txt
        echo "previous keys removed"
        ;;
      *)
        echo "usage: agave-keys [status | drop-previous [--ssh-deployed]]" >&2
        exit 2
        ;;
      esac
    '';
  };
in
{
  options.space.agave = {
    awaitImport = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Start Agave only once `agave-import` ran.";
    };
    keepPrevious = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Keep the tenant's replaced ssh key and age identity usable until `agave-keys drop-previous`.";
    };
  };

  config = lib.mkMerge [
    {
      environment.systemPackages = [
        import'
        export'
        rekey
      ];
    }

    {
      systemd.services = lib.genAttrs [ "agave" "agave-setup" "agave-tenant-keys" ] (_: {
        unitConfig.ConditionPathExists = stateReady;
      });
    }

    (lib.mkIf cfg.keepPrevious {
      environment.systemPackages = [ keys ];
      systemd.services.agave-tenant-keys-keep = {
        description = "Keep the tenant's replaced keys until its fleet knows the new ones";
        requiredBy = [ "agave-tenant-keys.service" ];
        before = [ "agave-tenant-keys.service" ];
        after = [ "${config.space.name}-secrets.service" ];
        requires = [ "${config.space.name}-secrets.service" ];
        unitConfig.ConditionPathExists = stateReady;
        path = [
          pkgs.age
          pkgs.coreutils
          # cmp
          pkgs.diffutils
          pkgs.gnugrep
          pkgs.openssh
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = tenant;
          Group = tenant;
          LoadCredential = [
            "tenant-ssh"
            "tenant-age"
          ];
        };
        script = ''
          set -eu
          umask 077
          cd "$HOME"
          k=.ssh/id_ed25519
          if [ -f "$k" ] && ! cmp -s "$k" "$CREDENTIALS_DIRECTORY/tenant-ssh"; then
            mkdir -p .ssh/previous
            to=.ssh/previous/$(ssh-keygen -l -f "$k" | cut -d' ' -f2 | tr -dc 'A-Za-z0-9' | cut -c1-20)
            [ -e "$to" ] || { cp "$k" "$to.new"; mv "$to.new" "$to"; }
            # the current key first, then the replaced ones (Agave's own
            # ~/.ssh/config includes config.d/*)
            mkdir -p .ssh/config.d
            {
              echo "IdentityFile ~/.ssh/id_ed25519"
              for f in .ssh/previous/*; do echo "IdentityFile ~/$f"; done
            } > .ssh/previous-keys.new
            mv .ssh/previous-keys.new .ssh/config.d/previous-keys
          fi
          a=.config/age/identities
          if [ -f "$a" ] && ! cmp -s "$a" "$CREDENTIALS_DIRECTORY/tenant-age"; then
            old=.config/sops/age/keys.txt
            mkdir -p "$(dirname "$old")"
            touch "$old"
            while IFS= read -r line; do
              case "$line" in
              AGE-*) grep -qxF -e "$line" "$old" || printf '%s\n' "$line" >> "$old" ;;
              esac
            done < "$a"
          fi
        '';
      };
      systemd.services.agave-tenant-rekey = {
        description = "Re-encrypt the connections' secrets for a replaced age identity";
        wantedBy = [ "agave.service" ];
        before = [ "agave.service" ];
        after = [ "agave-setup.service" ];
        unitConfig.ConditionPathExists = [
          "/home/${tenant}/.config/sops/age/keys.txt"
        ]
        ++ stateReady;
        path = [
          pkgs.age
          rekey
        ];
        serviceConfig = {
          Type = "oneshot";
          User = tenant;
          Group = tenant;
          # git in the tenant's own repository, outside the agent's sandbox
          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectSystem = "strict";
          ReadWritePaths = [ "/home/${tenant}" ];
        };
        script = ''
          id=$HOME/.config/age/identities
          for d in connections model-sources devices; do
            for f in "$HOME/fleet/secrets/$d"/*.age; do
              [ ! -f "$f" ] || age -d -i "$id" "$f" >/dev/null 2>&1 || exec agave-rekey to "$(age-keygen -y "$id")"
            done
          done
        '';
      };
    })
  ];
}
