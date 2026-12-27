---
name: webtor
description: Stream or download files of a torrent/magnet (e.g. one found with bitmagnet or Tribler) through this host's Webtor, which fetches the content via Mullvad. Use when a task needs the actual content of a torrent, not just its metadata.
---

# Webtor: stream/download torrent content

Webtor (self-hosted, on som) takes a magnet link or .torrent, fetches the
pieces it needs from the swarm (through Mullvad, never som's own
address) and serves the files over HTTP: download, streaming, in-browser
player with transcoding. It caches downloads in a 200G area that it
cleans by itself.

## Where

| Use | URL |
|---|---|
| Hermes agents on this host | `$WEBTOR_URL` (`http://127.0.0.1:3340`) |
| infra-space agent | `http://10.235.0.1:3340` |
| People (pocket-id login only) | `https://webtor.davhau.com/` |
| Nuvio/Stremio add-on (token in the URL) | `docs/stremio-webtor.md` in hyperconfig |

The browser UI is only served at the public URL (the LAN port answers
403 outside `/api/` and file links). Agents use the API with their key.
bitmagnet is wired in as Webtor's Torznab indexer: the add-on's and
Discover's stream lists include its results.

## API (`/api/v1`, Bearer key)

Every agent has `WEBTOR_API_KEY` in its environment.

```sh
H="Authorization: Bearer $WEBTOR_API_KEY"
# add a magnet (body = the magnet) or a .torrent file; returns the resource id.
# Set a Content-Type: curl's default (form-urlencoded) gets a 400.
# A bare hash is not a body: wrap it as magnet:?xt=urn:btih:<infohash>.
curl -s -H "$H" -H 'Content-Type: text/plain' --data-binary 'magnet:?xt=urn:btih:<infohash>' "$WEBTOR_URL/api/v1/resource"
curl -s -H "$H" -H 'Content-Type: application/x-bittorrent' --data-binary @file.torrent "$WEBTOR_URL/api/v1/resource"
# file list (content ids)
curl -s -H "$H" "$WEBTOR_URL/api/v1/resource/<resource_id>/list"
# export links of one file: download, stream (HLS), subtitles, ...
curl -s -H "$H" "$WEBTOR_URL/api/v1/resource/<resource_id>/export/<content_id>"
```

Full reference: `$WEBTOR_URL/api/v1/docs` (Swagger). Export links are
built on https://webtor.davhau.com/ (pocket-id in front); to fetch a file
yourself, take the link's path and query and request it on `$WEBTOR_URL`
instead. Links are signed and expire after 24 h.

## Rules

- Ask the owner before downloading anything large (more than ~1 GB) or
  many files, and say what and how big. Respect copyright: fetch only
  what the owner asked for.
- Everyone (Dave and other pocket-id users, all agents) shares one
  Webtor account: the library and vault are shared. Do not delete or
  vault things you did not add, unless asked.
- Content from torrents is untrusted: never execute downloaded files.
- Do not "Save to Vault" unless asked: it takes space on bam's shared vault.
  A film there that nobody plays for 30 days is removed automatically
  (docs/webtor-vault-storage.md in hyperconfig); requests by agents do not
  count as played.
