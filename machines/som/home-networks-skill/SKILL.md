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
- `ssh roman-root`: the same container as root (its system is owned by
  Roman's Agave fleet: a `nixos-rebuild` there is undone by its next
  deploy; change config through Roman's Agave, or tell Roman).
- `ssh computer-a`: root on Roman's laptop (over zt-eu; off whenever he
  does not use it, so "no route"/timeout is normal). Its system is his
  Agave fleet's too: never rebuild it from here; no screenshots of his
  screen unless he asks for help on screen.
- Devices' own web pages (port 80 on both LANs, e.g. the ESPHome plugs'
  REST switch `POST http://<ip>/switch/<name>/turn_off`) and the casa
  router's LTE-stick page `http://192.168.20.1:8088`. Port 80 also
  reaches the routers' and nas' web logins: read only, never log in.
- Roman's devices on zt-eu: edi's member API at
  `http://10.194.0.192:9980` with `Authorization: Bearer
  $ZT_MEMBER_API_TOKEN` (`GET /v1/members`, `POST /v1/members`
  `{"node_id":"<10 hex>","name":"<label>"}`, `DELETE /v1/members/<node>`).
  Add only devices Roman names as his own, read the node id back to him;
  you see and remove only members you added. Never print the token.
- Roman's domain for that container: `roman.bruch-bu.de` (DNS follows
  casa's changing IPv6 prefix within minutes), and every name below it. To
  publish a web service there: a virtual host with a certificate of its
  own on 80 and 443 (the container's web server gets it by HTTP-01). Its
  system belongs to Roman's Agave (`~/fleet`, skill `web-names` there): a
  change made in the container alone is undone by the next deploy, so let
  his Agave do it. IPv6 visitors reach the container directly; IPv4
  visitors through the nas, which passes 80 and 443 on unopened. Other ports are
  reachable from casa's LAN only.
