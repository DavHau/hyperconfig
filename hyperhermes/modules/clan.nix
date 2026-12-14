# Secrets of hyperhermes from clan vars, for a host in a clan
# (https://clan.lol). This flake does not depend on clan: the importing
# system brings clan-core's NixOS module, and without `clan.core.vars` this
# module does nothing. Each feature's part applies only where that
# feature's module is imported.
#
# Generator and file names are what the clan's vars store holds; renaming
# one orphans the stored secret.
#
# core, per agent the per-machine generator hermes-agent-ssh-<agent>: the
# agent's own ssh key, `key` readable by the agent only, `key.pub` public
# (clanLib.getPublicValue hands it to the hosts that authorize it). Its
# path becomes agents.<agent>.sshKeyFile, and with slots its public half
# agents.<agent>.slot.deployKey (the one key the agent's slot admits).
#
# teamclaude, per agent with teamclaude.enable the per-machine generator
# teamclaude-hermes-<agent>: the agent's gateway client key, root-only
# (only the agent unit's LoadCredential reads it), with the
# `sk-ant-oat01-` prefix of a Claude Code OAuth token. Its path becomes
# agents.<agent>.teamclaude.keyFile; the gateway's configuration declares
# the same var as client `<agent>`.
#
# wallet, with services.hyperhermes.wallet on (./wallet): phoenixd-seed
# (`seed`, phoenixd's only; back it up with
# `clan vars get <machine> phoenixd-seed/seed`) and phoenixd-api
# (`phoenix.conf`, the API password, group lightning-wallet) fill its
# seedFile and apiConfigFile.
#
# sso, with a front door (sso.frontDoor.host) the per-machine generator
# hermes-oauth2-proxy: its oauth2-proxy's cookie secret, root-only, path
# into sso.frontDoor.cookieSecretFile.
#
# dashboards, each agent's client secret oidc-client-hermes-<agent>
# (declared by whatever runs the clan's identity provider) restarts the
# agent and its dashboard: the secret reaches the .env when the agent
# restarts, and the dashboard reads it when it restarts after the agent.
#
# publish, with services.hyperhermes.publish on (./publish): the
# per-machine generator hermes-serve-oauth2-proxy, oauth2-proxy-serve's
# cookie secret, root-only, path into publish.cookieSecretFile; and the
# client secret oidc-client-hermes-serve (declared by whatever runs the
# clan's identity provider) restarts that proxy.
#
# mail, with services.hyperhermes.mail on (./mail): mailgate (`master`,
# `hook`, `lmtp`, `csrf`, root-only; Stalwart's and mailgate's internal
# secrets) fills mail.secrets, per mailbox agent mailgate-imap-<agent>
# (`password`, root-only; Stalwart reads it, the agent gets its own copy)
# fills agents.<agent>.mail.passwordFile (the same per remote mailbox,
# mail.remoteMailboxes.<name>.passwordFile), and with an owner page
# mailgate-oauth2-proxy (`cookie_secret`) fills
# mail.ownerPage.cookieSecretFile.
#
# android-apps, with services.hyperhermes.androidApps on
# (./android-apps.nix): the shared generator android-app-signing
# (`keystore.p12`, `password`, root-only) fills its keystoreFile and
# passwordFile. Back it up: a lost key means every phone uninstalls.
{
  config,
  lib,
  options,
  pkgs,
  ...
}:
let
  cfg = config.services.hyperhermes;
  # clan.core.vars is a submodule option; its generators live inside.
  hasClan = options ? clan.core.vars;
  # Feature modules this system imports.
  hasCore = options ? services.hyperhermes.package;
  hasTeamclaude = options ? services.hyperhermes.teamclaude;
  hasSso = options ? services.hyperhermes.sso.frontDoor;
  hasWallet = options ? services.hyperhermes.wallet;
  hasMail = options ? services.hyperhermes.mail.enable;
  mailOn = hasMail && cfg.mail.enable;
  mailboxes = lib.filterAttrs (_: a: a.mail.enable) cfg.agents // cfg.mail.remoteMailboxes;
  random = len: ''openssl rand -hex ${toString len} | tr -d '\n' '';
  # mailgate-dkim-<domain with dashes>: the clan var name scheme has no dots.
  dkimGenerator = d: "mailgate-dkim-${lib.replaceStrings [ "." ] [ "-" ] d}";
  hasSlots = options ? services.hyperhermes.slots;
  walletOn = hasWallet && cfg.wallet.enable;
  inherit (import ../lib/clan.nix) agentSshGenerator teamclaudeGenerator;
  generators = config.clan.core.vars.generators;
  ssoLib = import ../lib/sso.nix { inherit lib; };
  frontDoor = hasSso && cfg.sso.enable && cfg.sso.frontDoor.host != null;
  hasPublish = options ? services.hyperhermes.publish;
  publishOn = hasPublish && cfg.publish.enable;
  hasAndroidApps = options ? services.hyperhermes.androidApps;
in
{
  # Declared unconditionally (an `options ?` test here would recurse), so
  # hasMail looks for mail.enable, which only the mail module declares.
  options.services.hyperhermes.mail = {
    remoteMailboxes = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, ... }:
          {
            config.passwordFile = lib.mkIf hasClan (
              lib.mkDefault generators."mailgate-imap-${name}".files.password.path
            );
          }
        )
      );
    };
  };

  options.services.hyperhermes.agents = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, config, ... }:
        {
          config = {
            sshKeyFile = lib.mkIf hasClan (lib.mkDefault generators.${agentSshGenerator name}.files.key.path);
          }
          # Only where the generator exists (teamclaude.enable).
          // lib.optionalAttrs hasTeamclaude {
            teamclaude.keyFile = lib.mkIf (hasClan && config.teamclaude.enable) (
              lib.mkDefault generators.${teamclaudeGenerator name}.files.key.path
            );
          }
          // lib.optionalAttrs hasMail {
            mail.passwordFile = lib.mkIf hasClan (
              lib.mkDefault generators."mailgate-imap-${name}".files.password.path
            );
          }
          // lib.optionalAttrs hasSlots {
            slot.deployKey = lib.mkIf hasClan (
              lib.mkDefault generators.${agentSshGenerator name}.files."key.pub".value
            );
          };
        }
      )
    );
  };

  # optionalAttrs, not mkIf: without clan (or the feature) there is no
  # option to define.
  config = lib.optionalAttrs hasClan (
    lib.mkMerge [
      {
        clan.core.vars.generators = lib.mkMerge [
          (lib.optionalAttrs hasCore (
            lib.mapAttrs' (
              name: _:
              lib.nameValuePair (agentSshGenerator name) {
                files.key = {
                  secret = true;
                  owner = name;
                };
                files."key.pub".secret = false;
                runtimeInputs = [ pkgs.openssh ];
                script = ''
                  ssh-keygen -q -t ed25519 -N "" -C "${name}@${config.networking.hostName}" -f "$out"/key
                '';
              }
            ) cfg.agents
          ))

          (lib.optionalAttrs (hasCore && hasTeamclaude) (
            lib.mapAttrs' (
              name: _:
              lib.nameValuePair (teamclaudeGenerator name) {
                runtimeInputs = [ pkgs.openssl ];
                script = ''
                  printf 'sk-ant-oat01-%s' "$(openssl rand -hex 32)" > "$out/key"
                '';
                files.key.restartUnits = [ "hermes-agent-${name}.service" ];
              }
            ) (lib.filterAttrs (_: a: a.teamclaude.enable) cfg.agents)
          ))

          (lib.mkIf frontDoor {
            hermes-oauth2-proxy = {
              files.cookie_secret = { };
              runtimeInputs = [
                pkgs.coreutils
                pkgs.openssl
              ];
              # URL-safe base64: oauth2-proxy decodes no other base64 and
              # takes anything else as raw bytes, which must be 16, 24 or 32
              # long (standard base64 with a '+' or '/' is 44 raw bytes and
              # the proxy refuses to start).
              script = ''
                openssl rand -base64 32 | tr '+/' '-_' | tr -d '\n' > "$out"/cookie_secret
              '';
            };
          })

          (lib.mkIf (cfg.dashboards.enable or false) (
            lib.mapAttrs' (
              name: _:
              lib.nameValuePair "oidc-client-${ssoLib.clientIdOf name}" {
                files.secret.restartUnits = [
                  "hermes-agent-${name}.service"
                  "hermes-dashboard-${name}.service"
                ];
              }
            ) cfg.agents
          ))

          (lib.mkIf publishOn {
            hermes-serve-oauth2-proxy = {
              files.cookie_secret.restartUnits = [ "oauth2-proxy-serve.service" ];
              runtimeInputs = [
                pkgs.coreutils
                pkgs.openssl
              ];
              # 32 hex characters are 32 raw bytes: oauth2-proxy takes a
              # raw secret of that length as is.
              script = ''
                openssl rand -hex 16 | tr -d '\n' > "$out"/cookie_secret
              '';
            };
            "oidc-client-${ssoLib.publishClientId}".files.secret.restartUnits = [
              "oauth2-proxy-serve.service"
            ];
          })
        ];
      }

      (lib.optionalAttrs hasSso {
        services.hyperhermes.sso.frontDoor.cookieSecretFile = lib.mkIf frontDoor (
          lib.mkDefault generators.hermes-oauth2-proxy.files.cookie_secret.path
        );
      })

      (lib.optionalAttrs hasPublish {
        services.hyperhermes.publish.cookieSecretFile = lib.mkIf publishOn (
          lib.mkDefault generators.hermes-serve-oauth2-proxy.files.cookie_secret.path
        );
      })

      (lib.optionalAttrs hasWallet {
        services.hyperhermes.wallet = lib.mkIf walletOn {
          seedFile = lib.mkDefault generators.phoenixd-seed.files.seed.path;
          apiConfigFile = lib.mkDefault generators.phoenixd-api.files."phoenix.conf".path;
        };

        clan.core.vars.generators = lib.mkIf walletOn {
          phoenixd-seed = {
            files.seed = {
              secret = true;
              owner = "phoenixd";
              mode = "0400";
              restartUnits = [ "phoenixd.service" ];
            };
            runtimeInputs = [ (pkgs.python3.withPackages (ps: [ ps.mnemonic ])) ];
            script = ''
              python3 -c 'import mnemonic; print(mnemonic.Mnemonic("english").generate(128))' > "$out"/seed
            '';
          };

          phoenixd-api = {
            files."phoenix.conf" = {
              secret = true;
              owner = "phoenixd";
              group = "lightning-wallet";
              mode = "0440";
              restartUnits = [ "phoenixd.service" ];
            };
            runtimeInputs = [ pkgs.openssl ];
            script = ''
              printf 'http-password=%s\n' "$(openssl rand -hex 32)" > "$out"/phoenix.conf
            '';
          };
        };
      })

      (lib.optionalAttrs hasAndroidApps {
        services.hyperhermes.androidApps = lib.mkIf cfg.androidApps.enable {
          keystoreFile = lib.mkDefault generators.android-app-signing.files."keystore.p12".path;
          passwordFile = lib.mkDefault generators.android-app-signing.files.password.path;
        };

        clan.core.vars.generators = lib.mkIf cfg.androidApps.enable {
          android-app-signing = {
            # One key for every machine that serves the apps: a phone only
            # takes an update signed like the installed app.
            share = true;
            files."keystore.p12".restartUnits = [ "android-apps-sign.service" ];
            files.password.restartUnits = [ "android-apps-sign.service" ];
            runtimeInputs = [
              pkgs.openssl
              pkgs.coreutils
              pkgs.jdk21_headless
            ];
            script = ''
              ${random 24} > "$out/password"
              keytool -genkeypair -noprompt -storetype PKCS12 \
                -keystore "$out/keystore.p12" -alias hermes \
                -keyalg RSA -keysize 4096 -validity 36500 \
                -dname "CN=Hermes apps (hyperconfig)" \
                -storepass:file "$out/password" -keypass:file "$out/password"
            '';
          };
        };
      })

      (lib.optionalAttrs hasMail {
        services.hyperhermes.mail = lib.mkIf mailOn {
          secrets = lib.genAttrs [ "master" "hook" "lmtp" "csrf" ] (
            n: lib.mkDefault generators.mailgate.files.${n}.path
          );
          ownerPage.cookieSecretFile = lib.mkIf (cfg.mail.ownerPage.host != null) (
            lib.mkDefault generators.mailgate-oauth2-proxy.files.cookie_secret.path
          );
          # One DKIM key per sending domain; the public half is a public var
          # (it goes into DNS), read only once it exists.
          sending.dkimKeyFiles = lib.mkIf cfg.mail.sending.enable (
            lib.genAttrs cfg.mail.sending.domains (
              d: lib.mkDefault generators.${dkimGenerator d}.files.key.path
            )
          );
          # The public half: read from the vars directory by path once it
          # exists (the generator's `value` would make the DNS records
          # depend on the generator set, a cycle on hosts whose record
          # syncing adds generators).
          sending.dkimPublicKeys = lib.mkIf (cfg.mail.sending.enable && options ? clan.core.settings.directory) (
            lib.genAttrs cfg.mail.sending.domains (
              d:
              let
                file =
                  config.clan.core.settings.directory
                  + "/vars/per-machine/${config.clan.core.settings.machine.name}/${dkimGenerator d}/key.pub/value";
              in
              lib.mkDefault (if builtins.pathExists file then lib.trim (builtins.readFile file) else "")
            )
          );
        };

        clan.core.vars.generators = lib.mkIf mailOn (
          {
            mailgate = {
              files = lib.genAttrs [ "master" "hook" "lmtp" "csrf" ] (_: {
                restartUnits = [
                  "stalwart.service"
                  "mailgate.service"
                ];
              });
              runtimeInputs = [
                pkgs.openssl
                pkgs.coreutils
              ];
              script = ''
                for f in master hook lmtp csrf; do
                  ${random 32} > "$out/$f"
                done
              '';
            };
          }
          // lib.optionalAttrs (cfg.mail.ownerPage.host != null) {
            mailgate-oauth2-proxy = {
              files.cookie_secret.restartUnits = [ "oauth2-proxy-mailgate.service" ];
              runtimeInputs = [
                pkgs.coreutils
                pkgs.openssl
              ];
              # oauth2-proxy decodes a cookie secret only as URL-safe base64
              # and otherwise takes the raw bytes, which must then be 16, 24
              # or 32 long: standard base64 with a '+' or '/' is 44 raw bytes
              # and the proxy refuses to start. 32 hex characters are 32 raw
              # bytes.
              script = ''
                openssl rand -hex 16 | tr -d '\n' > "$out"/cookie_secret
              '';
            };
          }
          // lib.listToAttrs (
              map (
                d:
                lib.nameValuePair (dkimGenerator d) (lib.mkIf cfg.mail.sending.enable {
                  files.key.restartUnits = [ "stalwart.service" ];
                  files."key.pub".secret = false;
                  runtimeInputs = [
                    pkgs.openssl
                    pkgs.coreutils
                  ];
                  script = ''
                    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$out/key" 2>/dev/null
                    openssl pkey -in "$out/key" -pubout -outform DER | base64 -w0 > "$out/key.pub"
                  '';
                })
              ) cfg.mail.sending.domains
            )
          // lib.mapAttrs' (
            name: _:
            lib.nameValuePair "mailgate-imap-${name}" {
              files.password.restartUnits = [
                "stalwart.service"
                "mailgate-imap-passwords.service"
              ];
              runtimeInputs = [
                pkgs.openssl
                pkgs.coreutils
              ];
              script = ''
                ${random 24} > "$out/password"
              '';
            }
          ) mailboxes
        );
      })
    ]
  );
}
