# bitmagnet as som runs it: nixpkgs' package plus
# ./torznab-numeric-category.patch. Upstream writes the content type label
# ("movie", "tv_show") into each Torznab item's <category>, where Torznab
# clients expect the numeric Newznab id it already puts into
# torznab:attr name="category" (Jackett and Prowlarr write the id there
# too). Webtor's go-jackett parses it as a number and drops the whole
# response on a label, so Webtor's add-on found no streams. The patch's Go
# test (a real Torznab feed from the adapter) runs in postCheck.
{ pkgs }:
pkgs.bitmagnet.overrideAttrs (old: {
  patches = (old.patches or [ ]) ++ [ ./torznab-numeric-category.patch ];
  postCheck = (old.postCheck or "") + ''
    go test github.com/bitmagnet-io/bitmagnet/internal/torznab/adapter -run TestItemCategoryIsNumeric -v
  '';
})
