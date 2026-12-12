# Tribler's HTTP exposure, shared by ./default.nix and ./test.nix
# (checks.x86_64-linux.tribler), so the test exercises the exact rules som
# serves; the virtual hosts around them are ../lan-front's.
#
# Tribler's REST API wants a key (X-Api-Key) and is a full client API:
# downloads (PUT /api/downloads fetches content), settings (GET returns
# the key itself, POST rewrites the config), file browsing of the state
# dir (/api/files), URL fetching (POST /api/torrentinfo/uri), shutdown,
# upgrades. None of that is for the LAN, the agents or the public vhost.
# So nginx injects the key server-side (browsers never see it) only for a
# read/search allowlist, `$tribler_api_refuse` -> 403 for anything else:
#   - GET  /api/metadata/search/{local,completions}  local index search
#   - GET  /api/metadata/torrents/{popular,health}   (health = history of
#                               checks already made; not <infohash>/health,
#                               which starts a tracker scrape/swarm join
#                               with a client-chosen ?timeout=: the UI's
#                               per-torrent health button shows an error)
#   - PUT  /api/search/remote   ask peers (results land in the local index
#                               and stream over /api/events)
#   - GET  /api/statistics/{tribler,ipv8}  num_torrents, peers, db size
#   - GET  /api/events          the UI's event stream (search results)
#   - GET  /api/ipv8/overlays, /api/ipv8/overlays/statistics,
#          /api/ipv8/dht/statistics   network health
#   - GET  /, /ui/..., /docs... (static web UI and API docs; parts of the UI
#          that read settings or downloads show errors)
# PUT needs a CORS preflight cross-site, and aiohttp answers none, so a
# foreign page cannot start a remote search through a visitor's browser;
# ../lan-front's Fetch Metadata gate refuses cross-site requests on the
# LAN port and the public vhost alike (top-level GET navigations aside,
# which reach only side-effect-free routes here).
# A client-supplied key (header, ?key=, api_key cookie) is overwritten or
# stripped: the Cookie header never reaches Tribler.
_:
{
  backend,
  # Path of an nginx include file holding `proxy_set_header X-Api-Key "...";`
  # (a runtime secret on som, never in the store).
  keyInclude,
}:
{
  appendHttpConfig = ''
    map $request_uri $tribler_raw_refuse {
      default 0;
      "~^[^?]*(%|/\.|//)" 1;
      "~^[^/]" 1;
    }
    map "$request_method:$uri" $tribler_api_refuse {
      default 403;
      "~^GET:/api/metadata/search/(local|completions)$" 0;
      "~^GET:/api/metadata/torrents/(popular|health)$" 0;
      "~^PUT:/api/search/remote$" 0;
      "~^GET:/api/statistics/(tribler|ipv8)$" 0;
      "~^GET:/api/events$" 0;
      "~^GET:/api/ipv8/(overlays|overlays/statistics|dht/statistics)$" 0;
      "~^(GET|HEAD):/$" 0;
      "~^(GET|HEAD):/(ui|docs|static)(/[^?]*)?$" 0;
    }
  '';

  # nginx checks the normalized $uri but forwards the raw request path;
  # so the raw path must already be normal: no percent-encoding, dot
  # segments or empty segments in it ($tribler_raw_refuse), or an encoded
  # slash could reach aiohttp as a route the allowlist never saw.
  locations."/" = {
    proxyPass = "http://${backend}";
    extraConfig = ''
      if ($tribler_api_refuse) {
        return 403;
      }
      if ($tribler_raw_refuse) {
        return 403;
      }
      # The UI's event stream: no buffering, long-lived.
      proxy_buffering off;
      proxy_read_timeout 1h;
      proxy_set_header Cookie "";
      include ${keyInclude};
    '';
  };
}
