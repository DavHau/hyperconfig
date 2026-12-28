# An atproto PDS (tranquil-pds, nixpkgs' services.tranquil-pds) for our own
# accounts: each account's identity is a did:web the PDS hosts itself
# (did:web:<handle>), so no PLC directory and no third party holds it.
# Dave signs in with it to his self-hosted Agave (docs/agave.md); som's
# instance is ../../../machines/som/atproto-pds.nix.
#
# The PDS listens on 127.0.0.1:`port` behind this host's nginx, which owns
# TLS (`tls`): https://<hostname>/ is the PDS, and every account's handle
# host https://<handle>/ serves only /.well-known/did.json and
# /.well-known/atproto-did from it (Host kept: tranquil answers a Host below
# `handleDomain` with that handle's DID document). Only root and nginx may
# dial the port (nft table atproto-pds): others on a shared host would
# otherwise reach it past nginx with an X-Forwarded-For of their choosing,
# the address tranquil rate-limits logins by. tranquil's cache (ripple) is
# bound to loopback and keyed with RIPPLE_CLUSTER_KEY, so no local user can
# feed it.
#
# Settings checked against tranquil 0.8.0's crates/tranquil-config: invite
# codes required (no open signup), PDS-hosted did:web on, no relay crawl
# requests (firehose.crawlers empty), no mail (MAIL_FROM_ADDRESS unset), and
# the verified-channel gate off: without mail no account could ever verify
# one and sign in; the gate is meant for open signups, which this PDS has
# none of.
#
# Accounts (`accounts.<name>`) are made by atproto-pds-accounts.service
# (./accounts.py, as root, after every start and every change of the
# password var): an account that does not exist yet is created through
# createAccount, the first with the bootstrap invite code tranquil logs at a
# start with no users, every further one with a single-use code of its own.
# Exactly one account is the PDS's admin (`admin`). SECURITY: an admin can
# set any account's password (com.atproto.admin.updateAccountPassword) and so
# sign in as it, at an Agave too; the unit sets or clears the flag on every
# declared account at each run. An account's password is the prompt-free clan var
# atproto-pds-<name>-password, random until its owner sets one:
#   clan-secret-prompt <machine> atproto-pds-<name>-password password
# and a deploy: the var's restartUnits rerun the unit, which writes a
# changed value to the account (the users row's bcrypt hash, as tranquil's
# admin updateAccountPassword does) and, as a changed var may be a leaked
# password's rotation, deletes the account's sessions, OAuth tokens,
# remembered OAuth devices, pending authorizations and app passwords
# (passkeys and TOTP stay: remove unknown ones in the PDS's UI), then restarts tranquil-pds (its in-memory session cache). It
# writes only when the var differs from the last value it applied (bcrypt
# marker in /var/lib/atproto-pds-accounts), so a password changed in the
# PDS's own UI stays until the var changes again. bcrypt reads a password's
# first 72 bytes only, as tranquil's does. psql gets the hash on stdin, not
# in argv (/proc/*/cmdline is readable by every uid).
#
# Single sign-on (`sso`): tranquil's generic OIDC provider (SSO_OIDC_*,
# checked against tranquil 0.10.0's crates/tranquil-pds/src/sso and
# crates/tranquil-oauth-server/src/sso_endpoints.rs) puts a "sign in with
# <displayName>" button on the PDS's OAuth login page; the IdP's redirect
# URI is fixed by tranquil: https://<hostname>/oauth/sso/callback. tranquil
# maps a sign-in to an account ONLY by the IdP's `sub` (table
# external_identities, unique per provider+sub and per account+provider),
# never by email; an unknown `sub` lands on tranquil's SSO sign-up page,
# which needs an invite code like every signup here. An account's
# `ssoSubject` pins that row: the accounts unit writes exactly
# (did, 'oidc', ssoSubject) and drops any other oidc link to the account or
# of that subject, so only that IdP identity signs in as it (a link made in
# the PDS's UI is replaced at the next run). The client secret reaches
# tranquil as SSO_OIDC_CLIENT_SECRET from a systemd credential (the
# build-time config check would refuse a secret-less [sso.oidc] in the TOML).
#
# tranquil 0.10.0 does not bind an SSO sign-in to the browser that started
# it (login CSRF): anyone could create an OAuth request, start its SSO,
# hand the IdP link to the account's owner, whose live IdP session finishes
# it, and approve consent with the bare request_uri. The package carries
# ./tranquil-sso-browser-binding.patch: /oauth/sso/initiate
# sets a random HttpOnly cookie whose hash is the IdP `state`, the callback
# refuses a request without it, the authenticated request is bound to a
# device cookie made for that sign-in, and consent is refused from any
# browser without it.
# Not upstream yet (a report to tranquil is pending); drop
# it once tranquil ships an equivalent, and re-check on every bump.
#
# What an app says about itself (its client metadata) is checked before the
# sign-in pages use it: ./tranquil-client-links.patch keeps client_uri and
# logo_uri only as https links (client_uri on the client_id's own host) and
# takes redirect_uris only as the atproto OAuth profile allows them (it
# includes upstream's commit 2ebda140, after 0.10.0);
# ./tranquil-frontend-links.patch checks the kind of address again in the
# pages.
# tranquil 0.10.0 knows no tos_uri or policy_uri: check them the same way if
# a bump starts to show them. Drop each part upstream ships.
#
# After consent the browser goes back to the app through
# /oauth/authorize/redirect. ./tranquil-stored-redirect.patch (applies on top
# of tranquil-client-links.patch) makes that step take the address, `state`
# and response mode from the stored authorization request, found by its
# request_uri and the code issued for it; tranquil 0.10.0 takes them from the
# link. Not upstream yet (a report to tranquil is pending); drop it once
# tranquil looks the request up itself.
#
# /app/login starts a sign-in by itself. In tranquil 0.10.0 a failed start
# (server error, rate limit) was repeated at once, without limit;
# ./tranquil-login-retry.patch shows the error and a retry button instead.
# Not upstream; drop it once tranquil stops the loop.
#
# nginx adds the headers tranquil does not send: a Content-Security-Policy
# (`pageHeaders`; on /xrpc/ the one tranquil gives its blobs, which only
# matters to someone opening an answer as a page), nosniff and a
# Referrer-Policy. Scripts run only from the frontend's /assets/ and,
# by hash, the inline ones of the pages served; the hashes are computed at
# build time, so a bump carries its own (checks.atproto-pds-browser).
#
# The sign-in pages carry request_uri, code, state and tokens in their query:
# the host's access log leaves queries out (../nginx-log-no-query.nix, which
# comes with ../../clan/oidc's client role), and this vhost's error log, which
# would quote them, is as good as off (`emerg`; a PDS that does not answer
# still shows as 502 in the access log). tranquil
# 0.10.0 names the request_uri in its journal when a sign-up or the issue of a
# code fails; it stays usable for 10 minutes, and once somebody signed in with
# it, it can be renewed, again and again, at most an hour after it expired.
# ./tranquil-request-uri-logs.patch (on top of the patches above) drops it
# from those lines. Not upstream; drop it once tranquil stops logging it.
#
# `passwordless` accounts have no password at all (users.password_hash NULL,
# password_required false: what tranquil's own "remove password" writes): a
# password sign-in (createSession, the OAuth login form) cannot succeed,
# the login form sends the handle to the passkey step instead; SSO (and a
# passkey, if the owner adds one) remain. The first switch to passwordless
# also deletes the account's app passwords and remembered OAuth devices;
# sessions and OAuth grants stay (nothing leaked).
# Requires `sso` and a `ssoSubject`, so the account is never left with no
# way in. The account's password var is then not declared at all.
#
# Secrets: atproto-pds-secrets (JWT_SECRET, DPOP_SECRET, MASTER_KEY,
# RIPPLE_CLUSTER_KEY). MASTER_KEY encrypts the accounts' signing keys:
# never regenerate it, or every account's did:web key is lost.
# State: postgres database tranquil-pds and /var/lib/tranquil-pds (blobs),
# both in the clan backup (clan.core.postgresql dumps the database; state
# atproto-pds).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.atprotoPds;
  inherit (lib) mkOption types;
  pds = config.services.tranquil-pds;
  upstream = "http://127.0.0.1:${toString cfg.port}";
  stateDir = "/var/lib/atproto-pds-accounts";
  genOf = name: "atproto-pds-${name}-password";
  didOf = a: "did:web:${a.handle}";
  withPassword = lib.filterAttrs (_: a: !a.passwordless) cfg.accounts;

  accountsScript = pkgs.writers.writePython3 "atproto-pds-accounts" {
    libraries = [ pkgs.python3Packages.bcrypt ];
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./accounts.py);
  accountsConfig = pkgs.writeText "atproto-pds-accounts.json" (
    builtins.toJSON {
      url = upstream;
      unit = "tranquil-pds.service";
      self = "atproto-pds-accounts.service";
      inherit stateDir;
      database = pds.user;
      dbUser = pds.user;
      accounts = lib.mapAttrsToList (name: a: {
        inherit name;
        inherit (a)
          handle
          email
          admin
          passwordless
          ;
        did = didOf a;
        ssoSubject = if cfg.sso.enable then a.ssoSubject else null;
      }) cfg.accounts;
    }
  );

  # tranquil's page for iPhones that tests whether cookies are kept
  # (build_form_redirect_html); the build fails when a bump changes it.
  cookieTestScript = "document.forms[0].submit()";
  # map $atproto_pds_csp: the policy of the PDS's own pages. styles are
  # inline in the pages; images: an app's logo, avatars, QR codes, previews;
  # public.api.bsky.app: the account search of the page "controllers".
  pageHeaders =
    pkgs.runCommand "atproto-pds-csp.conf"
      {
        nativeBuildInputs = [ pkgs.python3 ];
        frontend = pds.settings.frontend.dir;
        inherit (pds.package) src;
        inherit cookieTestScript;
        inherit (cfg) hostname;
      }
      ''
        grep -qF "<script>$cookieTestScript</script>" \
          "$src/crates/tranquil-oauth-server/src/endpoints/authorize/mod.rs"
        python3 ${pkgs.writeText "atproto-pds-csp.py" ''
          import base64, hashlib, os, pathlib, re

          pages = sorted(pathlib.Path(os.environ["frontend"]).glob("*.html"))
          assert pages, "no pages in the frontend"
          scripts = {os.environ["cookieTestScript"]}
          for page in pages:
              for attrs, body in re.findall(r"<script\b([^>]*)>(.*?)</script>", page.read_text(), re.S):
                  if "src=" not in attrs:
                      scripts.add(body)
          hashes = sorted(
              "'sha256-" + base64.b64encode(hashlib.sha256(s.encode()).digest()).decode() + "'" for s in scripts
          )
          assets = f"https://{os.environ['hostname']}/assets/"
          policy = "; ".join([
              "default-src 'none'",
              " ".join(["script-src", assets, *hashes]),
              f"style-src {assets} 'unsafe-inline'",
              "img-src 'self' data: blob: https:",
              "connect-src 'self' https://public.api.bsky.app",
              "form-action 'self'",
              "base-uri 'none'",
              "frame-ancestors 'none'",
          ])
          answers = "default-src 'none'; frame-ancestors 'none'; sandbox"
          # $request_uri, as tranquil gets it: $uri is normalized
          print(f'map $request_uri $atproto_pds_csp {{ default "{policy}"; "~^/xrpc/" "{answers}"; }}')
        ''} > $out
      '';
in
{
  options.hyper.atprotoPds = {
    enable = lib.mkEnableOption "our own atproto PDS (tranquil-pds) with PDS-hosted did:web accounts";

    hostname = mkOption {
      type = types.str;
      example = "pds.example.com";
      description = "Public hostname of the PDS (its did:web documents' #atproto_pds endpoint is https://<hostname>).";
    };

    handleDomain = mkOption {
      type = types.str;
      example = "example.com";
      description = "Domain the accounts' handles sit directly below (tranquil's user_handle_domains).";
    };

    port = mkOption {
      type = types.port;
      default = 2583;
      description = "Loopback port of the PDS, behind nginx.";
    };

    tls = mkOption {
      type = types.attrsOf types.anything;
      default = {
        forceSSL = true;
        useACMEHost = cfg.hostname;
      };
      defaultText = lib.literalExpression "{ forceSSL = true; useACMEHost = cfg.hostname; }";
      description = "TLS part of the nginx virtual hosts (the PDS's and every handle's); the certificate is the machine's to provide.";
    };

    accounts = mkOption {
      default = { };
      description = "Accounts on the PDS, created and kept by atproto-pds-accounts.service.";
      type = types.attrsOf (
        types.submodule {
          options = {
            handle = mkOption {
              type = types.str;
              example = "alice.example.com";
              description = "Handle, directly below handleDomain; the account's DID is did:web:<handle>.";
            };
            email = mkOption {
              type = types.str;
              description = "The account's email (createAccount requires one; this PDS sends no mail).";
            };
            admin = mkOption {
              type = types.bool;
              default = false;
              description = "The PDS's administrator, who can take over every account on it; exactly one account.";
            };
            ssoSubject = mkOption {
              type = types.nullOr (types.strMatching "[A-Za-z0-9._:-]+");
              default = null;
              example = "f667e6fd-cdb5-445f-b224-61cc172e2876";
              description = "The `sub` of the one identity at the SSO provider that signs in as this account (Pocket ID: the user's id). Kept as the account's only SSO link.";
            };
            passwordless = mkOption {
              type = types.bool;
              default = false;
              description = "No password on the account (sign-in through SSO, or a passkey the owner adds); needs `sso` and `ssoSubject`.";
            };
          };
        }
      );
    };

    sso = {
      enable = lib.mkEnableOption "sign-in through an OpenID Connect provider (tranquil's generic OIDC SSO)";
      issuer = mkOption {
        type = types.str;
        example = "https://id.example.com";
        description = "OIDC issuer, exactly as the provider's ID tokens carry it in `iss`.";
      };
      clientId = mkOption {
        type = types.str;
        description = "Client id at the provider; its redirect URI is https://<hostname>/oauth/sso/callback.";
      };
      clientSecretFile = mkOption {
        type = types.str;
        description = "File holding the client secret (root-readable; passed as a systemd credential).";
      };
      displayName = mkOption {
        type = types.str;
        default = "SSO";
        description = "Button label on the PDS's login page.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions =
      lib.mapAttrsToList (name: a: {
        assertion =
          lib.hasSuffix ".${cfg.handleDomain}" a.handle
          && !lib.hasInfix "." (lib.removeSuffix ".${cfg.handleDomain}" a.handle);
        message = "hyper.atprotoPds.accounts.${name}.handle must be one label below ${cfg.handleDomain}.";
      }) cfg.accounts
      ++ lib.mapAttrsToList (name: a: {
        assertion = a.passwordless -> (cfg.sso.enable && a.ssoSubject != null);
        message = "hyper.atprotoPds.accounts.${name}.passwordless needs hyper.atprotoPds.sso.enable and a ssoSubject (else no way in).";
      }) cfg.accounts
      ++ [
        {
          assertion =
            let
              subs = lib.filter (s: s != null) (lib.mapAttrsToList (_: a: a.ssoSubject) cfg.accounts);
            in
            lib.length subs == lib.length (lib.unique subs);
          message = "hyper.atprotoPds.accounts: one ssoSubject may sign in as one account only.";
        }
        {
          assertion = cfg.accounts == { } || lib.count (a: a.admin) (lib.attrValues cfg.accounts) == 1;
          message = "hyper.atprotoPds.accounts: exactly one account must be `admin`.";
        }
      ];

    services.tranquil-pds = {
      enable = true;
      # Login CSRF fix, checked client links, stored redirect address,
      # no request_uri in the journal: see the header.
      package = pkgs.tranquil-pds.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [
          ./tranquil-sso-browser-binding.patch
          ./tranquil-client-links.patch
          ./tranquil-stored-redirect.patch
          ./tranquil-request-uri-logs.patch
        ];
      });
      database.createLocally = true;
      environmentFiles = [ config.clan.core.vars.generators.atproto-pds-secrets.files.env.path ];
      settings = {
        server = {
          host = "127.0.0.1";
          inherit (cfg) port hostname;
          user_handle_domains = [ cfg.handleDomain ];
          enable_pds_hosted_did_web = true;
          invite_code_required = true;
          disable_account_verification_gate = true;
          enable_caddy_on_demand_tls = false;
        };
        frontend.dir = pkgs.tranquil-pds-frontend.overrideAttrs (old: {
          patches = (old.patches or [ ]) ++ [
            ./tranquil-frontend-links.patch
            ./tranquil-login-retry.patch
          ];
        });
        firehose.crawlers = [ ];
        cache.ripple.bind_addr = "127.0.0.1:0";
      };
    };
    systemd.services.tranquil-pds = lib.mkMerge [
      { environment.NO_COLOR = "1"; }
      (lib.mkIf cfg.sso.enable {
        # Not in the TOML: its build-time check wants the secret there.
        environment = {
          SSO_OIDC_ENABLED = "true";
          SSO_OIDC_ISSUER = cfg.sso.issuer;
          SSO_OIDC_CLIENT_ID = cfg.sso.clientId;
          SSO_OIDC_DISPLAY_NAME = cfg.sso.displayName;
        };
        serviceConfig.LoadCredential = [ "sso-client-secret:${cfg.sso.clientSecretFile}" ];
        # Replaces upstream's ExecStart (`getExe package`, no arguments in
        # nixpkgs' module as of tranquil 0.10.0): re-check on bumps that it
        # gained no flags this wrapper would drop.
        serviceConfig.ExecStart = lib.mkForce (
          pkgs.writeShellScript "tranquil-pds-sso" ''
            SSO_OIDC_CLIENT_SECRET=$(< "$CREDENTIALS_DIRECTORY/sso-client-secret")
            export SSO_OIDC_CLIENT_SECRET
            exec ${lib.getExe pds.package} "$@"
          ''
        );
      })
    ];

    clan.core.vars.generators = {
      atproto-pds-secrets = {
        runtimeInputs = [ pkgs.openssl ];
        script = ''
          for k in JWT_SECRET DPOP_SECRET MASTER_KEY RIPPLE_CLUSTER_KEY; do
            printf '%s=%s\n' "$k" "$(openssl rand -hex 32)"
          done > "$out/env"
        '';
        files.env = {
          secret = true;
          restartUnits = [ "tranquil-pds.service" ];
        };
      };
    }
    // lib.mapAttrs' (
      name: _:
      lib.nameValuePair (genOf name) {
        runtimeInputs = [ pkgs.openssl ];
        # tranquil's createAccount wants a lower and an upper case letter
        # and a digit.
        script = ''
          printf 'Pds1-%s' "$(openssl rand -hex 24)" > "$out/password"
        '';
        files.password = {
          secret = true;
          restartUnits = [ "atproto-pds-accounts.service" ];
        };
      }
    ) withPassword;

    systemd.services.atproto-pds-accounts = lib.mkIf (cfg.accounts != { }) {
      description = "Create the atproto PDS's accounts, apply their password vars and SSO links";
      # and again after every start of the PDS
      wantedBy = [
        "multi-user.target"
        "tranquil-pds.service"
      ];
      requires = [ "tranquil-pds.service" ];
      after = [ "tranquil-pds.service" ];
      path = [
        config.services.postgresql.package
        config.systemd.package
        pkgs.util-linux
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${accountsScript} ${accountsConfig}";
        StateDirectory = "atproto-pds-accounts";
        StateDirectoryMode = "0700";
        LoadCredential = lib.mapAttrsToList (
          name: _: "${name}:${config.clan.core.vars.generators.${genOf name}.files.password.path}"
        ) withPassword;
        UMask = "0077";
      };
    };

    services.nginx = {
      enable = true;
      appendHttpConfig = "include ${pageHeaders};";
      virtualHosts = {
        ${cfg.hostname} = cfg.tls // {
          extraConfig = "error_log stderr emerg;";
          # tranquil's Prometheus endpoint (request paths and counts),
          # unauthenticated; nothing scrapes it.
          locations."= /metrics".return = "404";
          # needs no invite code: any account could make more, under free
          # names of the handle domain
          locations."~* ^/+xrpc/+_delegation\\.createDelegatedAccount".return = "404";
          locations."/" = {
            proxyPass = upstream;
            proxyWebsockets = true;
            recommendedProxySettings = true;
            extraConfig = ''
              client_max_body_size 1g;
              proxy_buffering off;
              proxy_request_buffering off;
              proxy_read_timeout 1h;
              proxy_send_timeout 1h;
              add_header Content-Security-Policy $atproto_pds_csp always;
              add_header Referrer-Policy same-origin always;
              proxy_hide_header X-Content-Type-Options;
              add_header X-Content-Type-Options nosniff always;
            '';
          };
        };
      }
      // lib.mapAttrs' (
        _: a:
        lib.nameValuePair a.handle (
          cfg.tls
          // {
            locations = {
              "= /.well-known/did.json" = {
                proxyPass = upstream;
                recommendedProxySettings = true;
              };
              "= /.well-known/atproto-did" = {
                proxyPass = upstream;
                recommendedProxySettings = true;
              };
              "/".return = "404";
            };
          }
        )
      ) cfg.accounts;
    };

    networking.nftables.enable = true;
    networking.nftables.tables.atproto-pds = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
        ${lib.concatMapStrings (r: "  ${r}\n") (
          (import ../loopback-gate.nix { inherit lib; }).allowOnlyRules {
            inherit config;
            where = "hyper.atprotoPds (services.nginx.user)";
            inherit (cfg) port;
            users = [ config.services.nginx.user ];
          }
        )}}
      '';
    };

    clan.core.postgresql = {
      enable = true;
      databases.${pds.user} = {
        # services.tranquil-pds creates it (database.createLocally).
        create.enable = false;
        service = "atproto-pds";
        restore.stopOnRestore = [
          "tranquil-pds.service"
          "atproto-pds-accounts.service"
        ];
      };
    };
    clan.core.state.atproto-pds.folders = [
      pds.dataDir
      stateDir
    ];
  };
}
