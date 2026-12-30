# The three home LANs, bridged over the clan zerotier network zt-eu
# (controller edi). Plain data; ./default.nix derives the rest from it:
#   - edi's controller config: the routes below, the IPv4 pool, each
#     router's pinned IPv4 (../modules/nixos/zt-eu-sites.nix);
#   - the routers' authorization (`allowedIds` of the zt-eu instance in
#     ../modules/flake-parts/nixosConfigurations.nix);
#   - the routers' own config: `nix run .#site-routers-apply` (./apply.py);
#   - playa's ISP router's DHCP: `nix run .#playa-isp-apply`
#     (../modules/flake-parts/apps.playa-isp-apply.nix).
#
# Routing: every zt-eu member installs a site's LAN prefixes via that site's
# router (ZeroTier's allowManaged, on by default); a router skips its own
# (the `via` is its own address). A route is installed regardless of what
# else the host has: ZeroTier does not look at the host's own routes, only
# at its zt addresses (OneService.cpp syncManagedStuff). It goes in with
# metric 5000 (LinuxNetLink.cpp), so a host's connected LAN route still
# wins, but the route is there.
{
  zerotier = {
    instance = "zt-eu";
    # zt-eu's IPv4: needed only to reach the IPv4-only LAN devices (ESPHome).
    # Collides with nothing in the fleet (10.42/10.43/10.64/10.77/10.99/
    # 10.147/10.233/10.241, the spaces' 10.235.0.0/28 and the hermes
    # desktop apps' 10.235.1.0/26 are taken).
    # Routers are pinned below .100 (their `ztIpv4`), and so are the
    # members in `pinned`; every other member draws from the pool.
    ipv4 = {
      subnet = "10.194.0.0/24";
      poolStart = "10.194.0.100";
      poolEnd = "10.194.0.250";
    };
    # Members whose zt-eu IPv4 something allows by address (a pool address
    # follows whoever is admitted next once its member is gone). edi's
    # controller pins them like the routers (../modules/nixos/zt-eu-sites.nix).
    pinned = {
      # som: edi's zt-member-api lets roman's hermes agent in by it
      # (../modules/nixos/zt-member-api/clients.nix `roman-hermes`).
      som = {
        ztNodeId = "294b1e152d";
        ztIpv4 = "10.194.0.90";
      };
    };
  };

  sites = {
    # Dave's home, where som, bam and amy (when home) sit on the LAN
    # directly. Its LAN is NOT routed over zt-eu: they would all get it as
    # a second route. LAN devices still reach the other sites through the
    # Beryl, masqueraded to its zt-eu IPv4.
    home = {
      router = {
        name = "cm-beryl";
        # Management address: the old zerotier net af415e486f4514ce.
        address = "192.168.194.4";
        ztNodeId = "224b430dcf";
        ztIpv4 = "10.194.0.4";
        # GL.iNet 4.11 (OpenWrt 21.02, fw3)
        zerotierSection = "gl";
        # The admin keys (Dave's, infra-space's) are installed; the
        # password from this var is only the fallback should key login
        # ever be refused.
        passwordVar = "router-cm-beryl/password";
        # GL's encrypted DNS (dnsproxy on 127.0.0.1:5453, dnsmasq's only
        # upstream) self-heals: unlimited respawn + a 1-minute watchdog
        # (./dns-guard.sh; the LAN lost DNS for 4 h on 2026-12-05).
        dnsGuard = true;
        # HW NAT offload (mtkhnat/PPE/QDMA) off: on 2026-12-05 the Beryl
        # panicked 19 times (GL 4.11.0, kernel 5.4.211), nearly every one on
        # a slab freelist pointer overwritten with the head of an outbound
        # WAN frame (router -> ISP gateway MACs), i.e. a DMA write into freed
        # memory, under bulk LAN->WAN flows that were HW-offloaded. GL 4.11.3
        # ships the same mtkhnat.ko/mtk_warp.ko. Analysis:
        # ~/.local/share/beryl-crash/ANALYSIS.md on infra-space.
        hwNat = false;
        # The Beryl's static DHCP leases (uci `dhcp.@host[]`), pool
        # .100-.249. `nix run .#home-dhcp-apply` converges them
        # (../tools/router-cm-beryl `dhcp-reservations converge`): matched
        # by MAC, undeclared host sections are deleted. `name` = the
        # dnsmasq host name (absent: none set). A device keeps its current
        # lease until it renews, so reserve the address it holds today.
        dhcp.reservations = {
          # TCL Google TV; HA's binary_sensor.tv_screen probes its port
          # 6466 and ../modules/nixos/tv-remote adb at this address.
          tv = {
            mac = "38:26:56:72:7a:9a";
            ip = "192.168.8.204";
            name = "tv";
          };
          # Pre-existing, unnamed (an ESP32, GL's UI tag esp32-58E7C0).
          esp32-58e7c0 = {
            mac = "d8:bc:38:58:e7:c0";
            ip = "192.168.8.10";
          };
          # Home Assistant Voice 09fcea on the va_client firmware: som's
          # voice-sophon-device admits only this address and its SLAAC v6
          # (../machines/som/configuration.nix). Unreserved, it moved from
          # .249 to .248 on 2026-12-19 and blinked red (no bridge).
          voice-pe = {
            mac = "20:f8:3b:09:fc:ea";
            ip = "192.168.8.248";
            name = "home-assistant-voice-09fcea";
          };
        };
        # LAN-only A records in the Beryl's dnsmasq (converged with the
        # reservations above, `nix run .#home-dhcp-apply`): som's public
        # names answer with its LAN IPv4 inside the home. Their public A is
        # sgp's borrowed IPv4, so an IPv4-only LAN client (the TV: no IPv6
        # address) streamed out the home uplink and back through wg-v4fwd:
        # ~30 Mbit/s for a 65 Mbit/s 4K remux, rebuffering every few
        # seconds (2026-12-20; 200 MB took 25 s that way, 0.7 s on the LAN).
        # Only A: AAAA still comes from upstream (dual-stack clients keep
        # som's public v6, already LAN). The names: the lan-front sites
        # (webtor.davhau.com serves the streams) and the Nuvio add-on's host
        # (../modules/nixos/nuvio-addon `host`).
        localDns = builtins.listToAttrs (
          map (name: {
            inherit name;
            value = "192.168.8.20"; # som on br0 (../machines/som/configuration.nix)
          }) (builtins.attrValues (import ../modules/nixos/lan-front/public-hosts.nix) ++ [ "tv.davhau.com" ])
        );
      };
      lan.ipv4 = "192.168.8.0/24";
      lan.ipv6 = null; # relayed provider prefix, no ULA
      # Public v6 that is LAN all the same: the provider /64 the Beryl
      # relays (som's container slots live in it), and the AIS ZTE's WAN
      # link (its upstream hop 2405:9800:b014::1, as seen from som
      # 2026-10-17; som's isolatedBlockedDestinations). Refused to
      # zt-eu-lan-guard's noLan users (../modules/nixos/zt-eu-lan-guard).
      lan.publicIpv6 = [
        "2405:9800:b901:94e3::/64"
        "2405:9800:b014::/64"
      ];
      routeLan = false;
      masqueradeFromLan = true;
      masqueradeToLan = false;
    };

    # Roman's playa: router-tossa is not the LAN's gateway (the ISP router
    # 192.168.10.1 is, and nothing announces an IPv6 default route), so LAN
    # hosts would answer zt-eu sources the wrong way: masquerade into the LAN.
    playa = {
      router = {
        name = "router-tossa";
        address = "192.168.194.10";
        ztNodeId = "571742a187";
        ztIpv4 = "10.194.0.10";
        # OpenWrt 23.05 (fw4); keys only (no passwordVar)
        zerotierSection = "sample_config";
        # Port 22 answers on the site's public IPv4 (seen from edi
        # 2026-12-31, a forward in the ISP router) and is brute-forced:
        # the stock dropbear takes keys only.
        sshPasswords = false;
        # The post-quantum ssh listener (../pkgs/dropbear-pq) beside the
        # stock dropbear: for roman on som (./default.nix routerState).
        pqSsh.port = 2222;
      };
      lan.ipv4 = "192.168.10.0/24";
      lan.ipv6 = "fd2a:8abf:35da::/48";
      routeLan = true;
      masqueradeFromLan = false;
      masqueradeToLan = true;
      # The LAN's gateway and DHCP server: Orange's Livebox Fibra (Arcadyan
      # PRV3399B), web UI only. `nix run .#playa-isp-apply` converges its
      # DHCP to this (../tools/router-playa-isp); undeclared reservations
      # are deleted. The pool is declared as found (the UI restarts the
      # router and drops reservations when it changes). Reservation names
      # are the labels the router stores, [A-Za-z0-9._-].
      ispRouter = {
        address = "192.168.10.1";
        user = "admin";
        passwordVar = "router-playa-isp/password";
        dhcp = {
          poolStart = "192.168.10.100";
          poolEnd = "192.168.10.250";
          leaseTime = 86400;
          reservations = {
            GL-MT6000 = {
              mac = "94:83:c4:a4:38:09";
              ip = "192.168.10.2";
            };
            homeassistant = {
              mac = "d8:3a:dd:ed:e0:a9";
              ip = "192.168.10.3";
            };
            tossa-pi = {
              mac = "b8:27:eb:8c:e2:b5";
              ip = "192.168.10.21";
            };
          };
        };
      };
    };

    # Roman's casa: router-waldkirch is the LAN's IPv4 gateway and its IPv6
    # default router (ra_default), so the LAN answers zt-eu sources itself.
    # nas sits on this LAN and gets its routes twice (see the header).
    casa = {
      router = {
        name = "router-waldkirch";
        address = "192.168.194.20";
        ztNodeId = "34d0757647";
        ztIpv4 = "10.194.0.20";
        # GL.iNet 4.9 (OpenWrt 21.02, fw3); keys only (no passwordVar)
        zerotierSection = "gl";
        pqSsh.port = 2222;
        # The LAN is NAT6'd ULA behind this router, and the FRITZ!Box in
        # front of it (192.168.178.1, not ours) lets inbound v6 reach only
        # this router's own WAN address. Roman's slot on nas
        # (../machines/nas/container-slots-data.nix) gets its web and ssh
        # ports there; roman.bruch-bu.de's AAAA follows that address.
        ipv6Forwards = [
          {
            to = (import ../machines/nas/container-slots-data.nix).ipv6;
            ports = [
              22
              80
              443
            ];
          }
        ];
      };
      lan.ipv4 = "192.168.20.0/24";
      lan.ipv6 = "fd99:a769:4eae::/48";
      routeLan = true;
      masqueradeFromLan = false;
      masqueradeToLan = false;
    };
  };
}
