# One agent's `hermes-self` skill: who it is, where it runs, its own
# gateway URL and how a person connects a browser, the Hermes Desktop app
# or a phone app to it. Without it an agent knew none of this: asked to
# connect a new desktop app, one guessed at tokens, ssh and "ask the
# admin", and mistook its own dashboard for the app.
#
# One generator for every agent: ../modules/dashboards (each agent with a
# hosted dashboard) and a deployment's agents that publish their dashboard
# another way (hyperconfig's infra-space) call it with their own values,
# all taken from their configuration, never typed in. Every fact in the
# text is the deployed login's: the dashboard gate is hermes' OIDC
# provider only (no token, password or basic auth: the dashboards module
# drops those keys), which the Desktop app detects from /api/status
# (auth_flows cookie + native_pkce) and signs in to through the system
# browser.
pkgs:
{
  # The agent (its login account on the host).
  agent,
  # The machine it runs on.
  host,
  # The dashboard's origin (agents.<a>.dashboard.url).
  url,
  # OIDC issuer the dashboard signs in against.
  issuer,
  # The login accounts admitted (sso.accounts.<a>).
  accounts,
  # The front door's origin with the per-account phone setup page, or null.
  frontDoor ? null,
}:
let
  inherit (pkgs) lib;
  accountList = lib.concatMapStringsSep ", " (a: "`${a}`") (lib.unique (lib.toList accounts));
in
import ./agent-skill.nix pkgs {
  name = "hermes-self";
  src = pkgs.writeTextDir "SKILL.md" ''
    ---
    name: hermes-self
    description: "Use when asked your address or to connect a Hermes app."
    ---

    # This hermes: ${agent} on ${host}

    You are the hermes agent `${agent}`, running on `${host}`, not
    on the user's computer. Your gateway (dashboard and the API every app
    talks to) is **${url}**.

    Sign-in: OIDC at ${issuer} (passkey), account ${accountList}; no
    other account gets in. Apps need no session token, API key or
    password: never create one or loosen the sign-in, and nothing needs
    installing on ${host}.

    Connecting:
    - Browser: ${url} (the dashboard).
    - Hermes Desktop (official app; with Nix flakes:
      `nix run github:NousResearch/hermes-agent#desktop`): on first start
      "Connect to existing Hermes", later Settings -> Gateways -> Add
      connection -> Remote gateway. Gateway URL: ${url}; Authentication:
      Sign in. The system browser opens ${issuer}: confirm with the
      passkey. A local install in the app is a separate, empty hermes,
      not you.
    - Phone: Hermes Mobile (Android) or Hermes Conduit (iPhone), Sign in
      with ${url}.${lib.optionalString (frontDoor != null) " Setup page with links: ${frontDoor}/app."}
  '';
}
