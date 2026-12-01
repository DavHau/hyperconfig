# tea (Gitea's CLI) logins for a bot account on Gitea/Forgejo forges, as
# functions shared by the spaces' forge logins (./forges.nix) and som's
# hermes agents' (../hermes-agent-forges.nix): the login template (tea's
# config.yml schema without tokens, a `credential` per login), the
# writer inlining the tokens (./forge-cli-config.sh), the `tea` wrapper
# pointing XDG_CONFIG_HOME at that config on tmpfs, and the post-deploy
# check (./forge-check.sh).
{ lib, pkgs }:
{
  # forges: host -> { user; credential; }; logins named after the host.
  template =
    name: forges: defaultForge:
    pkgs.writeText name (
      builtins.toJSON {
        logins = map (host: {
          name = host;
          url = "https://${host}";
          ssh_host = host;
          inherit (forges.${host}) user credential;
          default = host == defaultForge;
          # no /version round trip before every command (as `tea login add`
          # with its default `--no-version-check`)
          version_check = false;
        }) (lib.attrNames forges);
      }
    );

  # <name> <template> <credentials dir> <config.yml> <user>
  writeConfig =
    name:
    pkgs.writeShellApplication {
      inherit name;
      runtimeInputs = [
        pkgs.jq
        pkgs.coreutils
      ];
      text = builtins.readFile ./forge-cli-config.sh;
    };

  # tea reading its config from <configHome>/tea/config.yml.
  tea =
    name: configHome:
    pkgs.symlinkJoin {
      inherit name;
      paths = [ pkgs.tea ];
      nativeBuildInputs = [ pkgs.makeWrapper ];
      postBuild = ''
        wrapProgram $out/bin/tea --set XDG_CONFIG_HOME ${configHome}
      '';
    };

  check =
    name: tea: configFile:
    pkgs.writeShellApplication {
      inherit name;
      runtimeInputs = [
        tea
        pkgs.jq
      ];
      text = ''
        set -- ${configFile}
      ''
      + builtins.readFile ./forge-check.sh;
    };
}
