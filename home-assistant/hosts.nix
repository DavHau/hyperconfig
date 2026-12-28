# Roman's two Home Assistant instances (HA OS, not clan machines), as the
# state `nix run .#home-assistant-apply` converges them to
# (../modules/flake-parts/apps.home-assistant-apply.nix, ./remote.py).
# Plain data: rendered to JSON as it stands and shipped to each instance.
#
# Reached over the zerotier "home" net (../machines/som/roman-home-assistant.nix
# says which addresses and why): ssh lands in the SSH add-on, whose shell
# holds the Supervisor token for the Supervisor and Core APIs.
{ lib }:
let
  # Dave's keys, root on every clan machine (../modules/admin-ssh-keys.nix).
  adminKeys = lib.attrValues (import ../modules/admin-ssh-keys.nix);
  # Roman's hermes agent `roman` on som (its own key, clan var
  # hermes-agent-ssh-roman): root in the SSH add-on, so it can work on the
  # Pi (USB sticks, network tools) as Dave decided (2026-11-22).
  romanAgentKey = lib.trim (
    builtins.readFile ../vars/per-machine/som/hermes-agent-ssh-roman/key.pub/value
  );
  # infra-space, the fleet-admin agent (shared clan var infra-space-ssh):
  # root on every clan machine (../modules/nixos/infra-space/fleet-access.nix)
  # and, like Dave, here.
  infraSpaceKey = lib.trim (
    builtins.readFile ../vars/shared/infra-space-ssh/id_ed25519.pub/value
  );
  # Roman's hosted Agave instance (its tenant's main key,
  # ../modules/nixos/users/roman-keys.nix): root here too, the same access
  # as his hermes agent (Dave, D69).
  romanKeys = import ../modules/nixos/users/roman-keys.nix;
  agaveKeys = [
    romanKeys.agave-tenant
  ]
  # and his self-hosted one, which replaces it (docs/roman-agave-move.md)
  ++ lib.optional (romanKeys.agave-roman-tenant != null) romanKeys.agave-roman-tenant;

  instance = name: {
    # Core as seen from inside the add-on (login flow, the user's own
    # websocket); the Supervisor proxies only /api and the admin websocket.
    coreUrl = "http://homeassistant:8123";

    addons = {
      # "Advanced SSH & Web Terminal" (community repository). The session
      # runs in it, so remote.py changes its own options last and restarts it
      # detached.
      a0d7b954_ssh = {
        present = true;
        repository = "https://github.com/hassio-addons/repository";
        started = true;
        boot = "auto";
        network."22/tcp" = 22;
        options = {
          ssh = {
            username = "root";
            password = "";
            authorized_keys = adminKeys ++ [
              infraSpaceKey
              romanAgentKey
            ]
            ++ agaveKeys;
            sftp = false;
            compatibility_mode = false;
            allow_agent_forwarding = false;
            allow_remote_port_forwarding = false;
            allow_tcp_forwarding = false;
          };
          zsh = true;
          share_sessions = false;
          packages = [ ];
          init_commands = [ ];
        };
      };
      # The official SSH add-on: replaced by the one above. Where it still
      # holds the session and port 22 (casa), apply moves in two runs
      # (./remote.py): run 1 installs and starts a0d7b954_ssh
      # on 2222/tcp with the keys above and stops; rerun with
      # `--ssh-port 2222 <host>`: that session (in a0d7b954_ssh) uninstalls
      # core_ssh and moves a0d7b954_ssh to 22 (detached restart).
      core_ssh = {
        present = false;
        replacedBy = {
          slug = "a0d7b954_ssh";
          network."22/tcp" = 2222;
        };
      };
    };

    # Roman's hermes agent on som (../machines/som/roman-home-assistant.nix):
    # MCP and the admin REST/WebSocket API, so this user is an admin. It has
    # no password: apply mints its long-lived token through a throwaway one
    # and removes that again. local_only: HA refuses it from any public
    # address. Requests through edi's reverse proxy (playa.bruch-bu.de,
    # casa.bruch-bu.de, ../machines/edi/reverse-proxy.nix) count by the
    # client's address in X-Forwarded-For (`http` below), so the token works
    # from the LANs and zt-eu only, not from the internet.
    users.hermes-roman = {
      group_ids = [ "system-admin" ];
      local_only = true;
      is_active = true;
      token = {
        machine = "som";
        var = "ha-${name}-token/token";
        clientName = "hermes-roman (hyperconfig)";
        lifespanDays = 3650;
      };
    };

    # Roman's watch (../machines/som/pebble-link-roman.nix): its app Casa or
    # Playa calls through edi from wherever his phone is, so not local_only.
    # No admin, but like every user it sees and switches all devices of the
    # house. Token leaked or watch lost: `is_active = false` and apply. A
    # new token alone is not enough: the old one may have made others. Without
    # this block the user stays (apply deletes none): delete it there too.
    users.pebble-watch = {
      group_ids = [ "system-users" ];
      local_only = false;
      is_active = true;
      token = {
        machine = "som";
        var = "pebble-roman-home-assistant-${name}/token";
        clientName = "Pebble watch (hyperconfig)";
        lifespanDays = 3650;
      };
    };

    # Core's http settings (stable/pending pair in .storage/http since HA
    # 2026.10; YAML `http:` is ignored): trust edi's nginx as the reverse
    # proxy, so HA sees the internet client's address instead of edi's
    # private one. edi reaches both instances over the old zerotier "home"
    # net af415e486f4514ce at their 6plane address
    # (../machines/edi/reverse-proxy.nix), so it connects from its own:
    # fcc0:44a:86e6:a1d6:5b10::1 (fc, the net id folded to 32 bits, edi's
    # node id e6a1d65b10: fixed, unlike the net's pool IPv4). Anyone else
    # sending X-Forwarded-For gets 400.
    http = {
      use_x_forwarded_for = true;
      trusted_proxies = [ "fcc0:44a:86e6:a1d6:5b10::1/128" ];
    };

    # "Model Context Protocol Server" (mcp_server, single entry): the Assist
    # API only.
    configEntries.mcp_server.options = {
      all_llm_apis = false;
      llm_hass_api = [ "assist" ];
      require_admin = false;
      read_only = false;
    };

    # Built-in integrations replaced by a patched copy of the running HA
    # version's own (apply.py builds it, remote.py installs it as a custom
    # component where a config entry of the domain exists and restarts
    # Core). Drop an entry once upstream carries its patch; apply removes
    # the override by itself when the running HA already does.
    patchedIntegrations = {
      # Follow a camera that rebooted onto a new DHCP address (the flow
      # trusted the last poll, and probed before the camera's API was up).
      reolink.patch = ./patches/reolink-dhcp-follow-ip.patch;
    };
  };
in
{
  playa =
    let
      i = instance "playa";
    in
    i
    // {
      address = "192.168.10.3";
      sshPort = 22;
      # Roman's hosted Agave instance, an admin like hermes-roman (Dave, D69:
      # equal access; casa already has an admin token of Roman's own there).
      # Its token goes into nas's var (../machines/nas/container-slots.nix),
      # handed to his container slot on nas, which Agave reaches as `roman`;
      # calls come from the slot's casa address (private, so allowed;
      # local_only refuses it from the internet, see hermes-roman above).
      users = i.users // {
        agave-roman = {
          group_ids = [ "system-admin" ];
          local_only = true;
          is_active = true;
          token = {
            machine = "nas";
            var = "ha-playa-agave-token/token";
            clientName = "agave-roman (hyperconfig)";
            lifespanDays = 3650;
          };
        };
      };
    };
  casa = instance "casa" // {
    address = "192.168.20.3";
    sshPort = 22;
  };
}
