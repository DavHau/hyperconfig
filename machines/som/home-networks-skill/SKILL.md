---
name: home-networks
description: Roman's two home networks (playa, casa) and their Home Assistant instances; read before touching devices there.
---

som routes directly into both home LANs:

| site | LAN | Home Assistant |
|---|---|---|
| playa | 192.168.10.0/24, fd2a:8abf:35da::/48 | 192.168.10.3:8123 |
| casa | 192.168.20.0/24, fd99:a769:4eae::/48 | 192.168.20.3:8123 |

- Home Assistant: the `ha-playa` / `ha-casa` MCP servers if you have them;
  for everything else the REST/WebSocket API with `$HA_PLAYA_TOKEN` /
  `$HA_CASA_TOKEN` (admin) if set. Otherwise you have no HA credentials.
- ESPHome devices: see the `esphome` skill if you have it. Never build
  firmware on the Home Assistant hosts.
- Root shell on the Home Assistant Pis (roman only): `ssh playa-pi` and
  `ssh casa-pi` land as root in the "Advanced SSH & Web Terminal" add-on
  (HA OS). From there: `ha` CLI (`ha os info`, `ha hardware info` lists USB
  devices, `ha addons`), USB sticks under `/media` once HA mounts them,
  network tools on the Pi's own LAN. Protection mode is on, so the host
  itself (docker, systemd) is out of reach. Never reboot the Pi or restart
  Home Assistant, the add-on or the network without telling Roman first,
  and never change the add-on's own options (its `authorized_keys` are
  managed by Dave's config and overwritten on the next apply).
- Root shell on the sites' routers (roman only): `ssh router-waldkirch`
  (casa) and `ssh router-tossa` (playa), GL.iNet routers
  running OpenWrt, over a post-quantum-only ssh listener (port 2222; the
  stock dropbear on 22 does not take your key). Read first, change little:
  a wrong firewall, network or wireless change cuts the whole site off,
  you included. Never upgrade the firmware, reset, reboot or touch
  `/etc/dropbear-pq`, `/etc/init.d/dropbear-pq` or the stock dropbear's
  config without telling Roman first; their keys are managed by Dave's
  config. No sftp/scp there: copy with `ssh router-x 'cat > f' < f`.
- `ssh nas` (roman only): Roman's own NixOS container on the nas (user
  `roman`, home `/home/roman` on its encrypted pool; Roman is root there
  via `sudo`, its config is `/etc/nixos`). Not the nas itself.
- Roman's domain for that container: `roman.bruch-bu.de` (DNS follows
  casa's changing IPv6 prefix within minutes). To publish a web service
  there: listen on port 80 (and 443 with its own certificate for IPv6
  visitors), open the port in `networking.firewall.allowedTCPPorts` in
  `/etc/nixos`, rebuild. IPv6 visitors reach the container directly (ports
  22/80/443 only); IPv4 visitors reach it through the nas, which serves
  https for that name and passes requests on to port 80. Other ports are
  reachable from casa's LAN only.
