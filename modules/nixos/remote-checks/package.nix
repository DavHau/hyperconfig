# The two programs of ./default.nix: server (./server.py) and client
# (./client.py, `remote-check`). host = where the client goes by default.
{
  pkgs,
  host ? "",
}:
let
  python = pkgs.writers.writePython3Bin;
  flakeIgnore = [
    "E501"
    "W503"
  ];
in
{
  server = python "remote-checks" { inherit flakeIgnore; } (builtins.readFile ./server.py);
  client = python "remote-check" { inherit flakeIgnore; } (
    builtins.replaceStrings [ "@host@" ] [ host ] (builtins.readFile ./client.py)
  );
}
