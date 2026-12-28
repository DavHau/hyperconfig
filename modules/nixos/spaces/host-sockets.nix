# `hyper.spaces.<name>.hostSockets.<socket>`: one Unix socket of a service on
# this host, usable by one account of the space. A confined space reaches no
# port of this host (./host.nix `confine`), so it comes as a file, not over the
# veth as infra-space's (../infra-space/agent-tools.nix `sockets`).
#
#   guest <guestSocket> -> /run/space-sockets/<socket> (bound read-only,
#   idmapped) -> socket unit here -> systemd-socket-proxyd as `user` -> `socket`
#
# The service sees a connection of its own `user`, never one of the guest's,
# and the guest never gets a directory of the service: only this one socket.
# Its file belongs to the guest account's uid, 0600, below a directory that
# only root enters here, so no account of this host and no other space has it.
# User: ../pebble-link.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  root = "/run/space-sockets";
  spaces = lib.filterAttrs (_: s: s.enable && s.hostSockets != { }) config.hyper.spaces;
  each = f: lib.concatMapAttrs (space: s: lib.concatMapAttrs (f space) s.hostSockets) spaces;
  unit = space: name: "space-socket-${space}-${name}";
in
{
  options.hyper.spaces = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule {
        options.hostSockets = lib.mkOption {
          default = { };
          description = "Unix sockets of this host's services that one account of the space may use.";
          type = lib.types.attrsOf (
            lib.types.submodule {
              options = {
                socket = lib.mkOption {
                  type = lib.types.str;
                  description = "The service's socket on this host.";
                };
                user = lib.mkOption {
                  type = lib.types.str;
                  description = "Account of this host that may open it; the proxy runs as it.";
                };
                guestSocket = lib.mkOption {
                  type = lib.types.str;
                  description = "Where the space finds it.";
                };
                guestUser = lib.mkOption {
                  type = lib.types.str;
                  description = "The account in the space that may use it, besides the space's root.";
                };
              };
            }
          );
        };
      }
    );
  };

  config = {
    systemd.tmpfiles.rules = lib.optionals (spaces != { }) (
      [ "d ${root} 0700 root root -" ]
      ++ lib.mapAttrsToList (space: _: "d ${root}/${space} 0755 root root -") spaces
    );

    systemd.sockets = each (
      space: name: s: {
        ${unit space name} = {
          description = "${name}'s socket for the space ${space}";
          wantedBy = [ "sockets.target" ];
          after = [ "systemd-tmpfiles-setup.service" ];
          listenStreams = [ "${root}/${space}/${name}" ];
          socketConfig = {
            SocketMode = "0600";
            # By number: the account exists in the guest only, and SocketUser=
            # wants one of this host.
            ExecStartPost = "${pkgs.coreutils}/bin/chown ${
              toString config.containers.${space}.config.users.users.${s.guestUser}.uid
            } ${root}/${space}/${name}";
          };
        };
      }
    );
    systemd.services =
      each (
        space: name: s: {
          ${unit space name} = {
            description = "Forward ${name}'s socket from the space ${space}";
            # systemd starts no socket whose service still runs
            partOf = [ "${unit space name}.socket" ];
            serviceConfig = {
              ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd ${s.socket}";
              User = s.user;
              PrivateTmp = true;
              PrivateNetwork = true;
              RestrictAddressFamilies = "AF_UNIX";
              ProtectSystem = "strict";
              ProtectHome = true;
              NoNewPrivileges = true;
              CapabilityBoundingSet = "";
            };
          };
        }
      )
      // lib.mapAttrs' (
        space: s:
        lib.nameValuePair "container@${space}" rec {
          # the directory of the bind below; the sockets themselves may restart
          wants = map (name: "${unit space name}.socket") (lib.attrNames s.hostSockets);
          after = wants;
        }
      ) spaces;

    containers = lib.mapAttrs (space: s: {
      extraFlags = [
        "--bind-ro=${root}/${space}:${root}${lib.optionalString s.privateUsers ":idmap"}"
      ];
      config.systemd.tmpfiles.rules = lib.mapAttrsToList (
        name: x: "L+ ${x.guestSocket} - - - - ${root}/${name}"
      ) s.hostSockets;
    }) spaces;
  };
}
