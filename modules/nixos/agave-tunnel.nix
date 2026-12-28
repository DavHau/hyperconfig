/*
  Agave's tunnel on every fleet machine but the installer (the
  `agave-tunnel` importer instance in
  modules/flake-parts/nixosConfigurations.nix; docs/agave.md): upstream's
  tunnel module alone (agave's template/modules/agave-tunnel.nix, the part
  of nixosModules.fleet that dials the instance; no desktop, no Wi-Fi, no
  dongle link), dialing Dave's Agave at agave.davhau.com (the agave-fleet
  space on som, ./spaces/agave) as ssh inside TLS on 443, which
  som's SNI router passes through to Agave.

  What it gives Agave: this machine's sshd on a unix socket inside the
  Agave guest, so Agave shows the machine online; root through that
  socket only is ./agave-root-access.nix (imported here).

    - The tunnel pins the guest's ssh host key, the public value of som's
      space-agave-fleet-hostkey, read from the repo (clanLib.getPublicValue,
      as ./spaces/public.nix). Before it is generated the unit is left out
      (a warning says so) and evaluation goes on.
    - Its own key is upstream's per-machine generator `agave-tunnel` (no
      prompt; every machine's already exists). Agave reads its public half
      from the repo (vars/per-machine/<m>/agave-tunnel/) and admits it for
      its tunnel login, restricted to the socket forward.
    - sgp owns the public IPv4 som serves agave.davhau.com on, and its own
      connections to that address stay on sgp (only arriving ones are
      DNATed, ./ipv4-forward.nix): there the name resolves to som's end of
      the forwarding tunnel instead.
    - Outbound on 443 only.
*/
{
  config,
  lib,
  pkgs,
  options,
  inputs,
  ...
}:
let
  server = "agave.davhau.com";
  hostKey =
    let
      v = inputs.clan-core.clanLib.getPublicValue {
        flake = config.clan.core.settings.directory;
        machine = "som";
        generator = "space-agave-fleet-hostkey";
        file = "ssh_host_ed25519_key.pub";
        default = null;
      };
    in
    if v == null then null else lib.trim v;
  isGateway = (options ? hyper.ipv4Forward) && config.hyper.ipv4Forward.role == "gateway";
in
{
  imports = [
    "${inputs.agave}/template/modules/agave-tunnel.nix"
    ./agave-root-access.nix
  ];

  config = lib.mkMerge [
    {
      agave.tunnel = {
        inherit server;
        tls = true;
        # placeholder until the var exists; the unit is left out then
        hostKey = if hostKey != null then hostKey else "ssh-ed25519 not-generated-yet";
      };

      systemd.services.agave-tunnel.enable = hostKey != null;

      # Quiet while Agave is unreachable or doesn't list this machine yet.
      # Upstream's unit reruns ssh every 5 s (Restart=always, RestartSec=5,
      # no start limit), and every switch then reports "failed:
      # agave-tunnel.service": switch-to-configuration counts a service in
      # auto-restart whose last exit was non-zero as failed. Here each run
      # is one ssh session followed by a pause, then exits 0; systemd
      # reruns it 5 s later as before, so a changed tunnel still takes over
      # at the next reconnect (restartIfChanged is off upstream). The pause
      # doubles from 5 s up to 5 min (state in /run) and drops to none
      # after an attempt that lasted a minute (a session): a dropped
      # tunnel, say Agave restarting, reconnects within seconds. systemd's
      # own RestartSteps would not do: it resets only on an explicit start.
      # The forward is upstream's (`sshd` in agave-tunnel.nix: the socket
      # takes clan's machine name); an upstream change there needs the same
      # change here.
      #
      # -F none (ssh takes options after the host too): no ssh_config. With
      # ./ssh.nix's ControlMaster auto + ControlPersist the tunnel's ssh
      # became a multiplexing master: it went to the background once the
      # forward was up and the foreground ssh ended with status 0, so this
      # script paused as after a failure and its exit then killed the
      # working tunnel, every 5 min. A lost or refused connection is 255;
      # status 0 is an ssh that went to the background or was terminated,
      # and is logged as that.
      systemd.services.agave-tunnel.serviceConfig.ExecStart = lib.mkForce (
        pkgs.writeShellScript "agave-tunnel" ''
          state=/run/agave-tunnel-backoff
          delay=$(cat "$state" 2>/dev/null || true)
          case "$delay" in "" | *[!0-9]*) delay=0 ;; esac
          start=$SECONDS
          rc=0
          ${config.agave.tunnel.ssh "/run/agave/infra/${config.clan.core.settings.machine.name}.sock:localhost:22"} -F none || rc=$?
          lasted=$((SECONDS - start))
          if [ "$lasted" -ge 60 ]; then delay=0; fi
          next=$((delay == 0 ? 5 : (delay * 2 > 300 ? 300 : delay * 2)))
          echo "$next" > "$state"
          if [ "$rc" = 0 ]; then
            echo "<4>agave-tunnel: ssh left with status 0 after ''${lasted}s (went to the background, or was terminated?), next attempt in $((delay + 5))s"
          else
            echo "agave-tunnel: connection failed or lost after ''${lasted}s (ssh status $rc), next attempt in $((delay + 5))s"
          fi
          sleep "$delay"
        ''
      );
      warnings = lib.optional (hostKey == null) "agave-tunnel: som's space-agave-fleet-hostkey is not generated yet; the tunnel is left out until it is.";
    }
    (lib.optionalAttrs (options ? hyper.ipv4Forward) {
      networking.hosts = lib.mkIf isGateway {
        ${config.hyper.ipv4Forward.backendAddress} = [ server ];
      };
    })
  ];
}
