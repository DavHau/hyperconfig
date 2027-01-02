# bitmagnet as som runs it: nixpkgs' package plus
# ./torznab-numeric-category.patch. Upstream writes the content type label
# ("movie", "tv_show") into each Torznab item's <category>, where Torznab
# clients expect the numeric Newznab id it already puts into
# torznab:attr name="category" (Jackett and Prowlarr write the id there
# too). Webtor's go-jackett parses it as a number and drops the whole
# response on a label, so Webtor's add-on found no streams. The patch's Go
# test (a real Torznab feed from the adapter) runs in postCheck.
#
# ./dht-short-nodeaddr.patch: CVE-2026-156779 (bitmagnet <= 0.10.0, no
# release fix yet). NodeAddr.UnmarshalBinary made a slice of len(b)-2
# without checking len(b) >= 2; bencode re-panics runtime errors, so any
# host that can send a UDP datagram to the crawler's DHT socket could end
# the process with one packet (query or reply; an "ip" or "values" entry
# shorter than 2 bytes). Now an error,
# the datagram is dropped. Drop the patch once nixpkgs' bitmagnet has the
# length check (internal/protocol/dht/nodeaddr.go).
#
# ./crawler-known-hashes.patch: the crawler looked up every infohash the DHT
# offered (~230/s) in the database, although 99.4 % of them were either not
# indexed or indexed and fresh; at 6.5 M torrents that made it som's biggest
# disk reader. Bloom filters now answer those. Its Go test runs in postCheck,
# with the filters' SQL on a real postgres.
#
# ./banned-names.patch: what the classifier's banned keywords miss (its header
# says what), further keywords from a private file, and the commands
# `bitmagnet banlist count|purge` that ./banlist.nix runs. Its Go tests run in
# postCheck on the same postgres, with harmless placeholder words.
#
# ./strict-match.patch: films and series whose torrent name is mangled, carries
# a site's prefix or says nothing, recognised by the names of their video files
# as well, and only where everything agrees on one work; `bitmagnet rematch`
# for what is already indexed, `--old` to correct wrong matches of older rules
# (./rematch.nix). Its Go tests run in postCheck,
# the pass on a real postgres.
{ pkgs }:
pkgs.bitmagnet.overrideAttrs (old: {
  patches = (old.patches or [ ]) ++ [
    ./torznab-numeric-category.patch
    ./dht-short-nodeaddr.patch
    ./crawler-known-hashes.patch
    ./banned-names.patch
    ./strict-match.patch
  ];
  nativeCheckInputs = (old.nativeCheckInputs or [ ]) ++ [ pkgs.postgresql_17 ];
  postCheck = (old.postCheck or "") + ''
    go test github.com/bitmagnet-io/bitmagnet/internal/torznab/adapter -run TestItemCategoryIsNumeric -v
    go test github.com/bitmagnet-io/bitmagnet/internal/protocol/dht -run TestNodeAddrShortIsError -v
    initdb -D $TMPDIR/pg -A trust -U test >/dev/null
    pg_ctl -D $TMPDIR/pg -o "-k $TMPDIR -c listen_addresses=" -l $TMPDIR/pg.log -w start
    KNOWN_HASHES_TEST_DSN="host=$TMPDIR user=test dbname=postgres" \
      go test github.com/bitmagnet-io/bitmagnet/internal/dhtcrawler -run TestKnownHashes -v
    BANLIST_TEST_DSN="host=$TMPDIR user=test dbname=postgres" \
      go test -p 1 github.com/bitmagnet-io/bitmagnet/internal/banlist/... github.com/bitmagnet-io/bitmagnet/internal/processor -v
    go test github.com/bitmagnet-io/bitmagnet/internal/classifier/... -v -run 'TestStrict|TestJsonSchema|TestClassifier'
    REMATCH_TEST_DSN="host=$TMPDIR user=test dbname=postgres" \
      go test github.com/bitmagnet-io/bitmagnet/internal/processor/rematch -v
    pg_ctl -D $TMPDIR/pg -m immediate stop
  '';
})
