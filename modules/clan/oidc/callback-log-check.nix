# Assertions: no sign-in code in this host's nginx error log
# (../../nixos/nginx-log-no-query.nix says why). For every callback URL that
# one of the vhosts answers, the location nginx picks must log only `emerg`
# and send `Referrer-Policy: strict-origin`; a vhost that logs only `emerg`
# as a whole needs neither. Callbacks no vhost here answers are skipped: the
# nginx that takes them from outside is another machine's. One behind it that
# knows the site under another name is seen only if its vhost lists the public
# name in serverAliases, as bam's Nextcloud does.
#
# Hosts match by serverName (or the vhost's name) and serverAliases; a `*`
# label in a callback stands for any one label. Such a pattern also covers
# hosts that take no sign-in (hyperhermes' public ports): those without a
# location for the path are skipped. Not looked at: vhosts with a wildcard or
# regex server name, `~*` locations, and regexes with PCRE-only syntax.
{ lib }:
{ virtualHosts, callbackURLs }:
let
  emerg = "error_log stderr emerg;";
  referrer = "add_header Referrer-Policy strict-origin always;";
  good = c: lib.hasInfix emerg c && lib.hasInfix referrer c;

  vhosts = lib.mapAttrsToList (name: v: {
    names = [ (if v.serverName != null then v.serverName else name) ] ++ v.serverAliases;
    inherit (v) extraConfig locations;
  }) virtualHosts;

  # exact, else the longest prefix if it is a `^~` one, else every matching
  # regex, else that prefix
  locationsFor =
    locations: path:
    let
      keys = lib.attrNames locations;
      regexes = lib.filter (
        k:
        let
          r = lib.removeSuffix "\"" (lib.removePrefix "\"" (lib.removePrefix "~ " k));
        in
        lib.hasPrefix "~ " k
        && !lib.hasInfix "(?" r
        && builtins.match ".*\\\\[a-zA-Z].*" r == null
        && builtins.match "${lib.optionalString (!lib.hasPrefix "^" r) ".*"}(${r}).*" path != null
      ) keys;
      prefixOf = lib.removePrefix "^~ ";
      prefixes = lib.sort (a: b: lib.stringLength (prefixOf a) > lib.stringLength (prefixOf b)) (
        lib.filter (k: lib.hasPrefix "/" (prefixOf k) && lib.hasPrefix (prefixOf k) path) keys
      );
      longest = lib.take 1 prefixes;
    in
    if locations ? "= ${path}" then
      [ "= ${path}" ]
    else if regexes == [ ] || lib.any (lib.hasPrefix "^~ ") longest then
      longest
    else
      regexes;
in
lib.concatMap (
  url:
  let
    parts = lib.splitString "/" url;
    host = lib.elemAt parts 2;
    path = "/" + lib.concatStringsSep "/" (lib.drop 3 parts);
    hostRegex = lib.replaceStrings [ "\\*" ] [ "[^.]+" ] (lib.escapeRegex host);
    answers =
      v:
      lib.any (n: builtins.match hostRegex n != null) v.names
      && (!lib.hasInfix "*" host || lib.subtractLists [ "/" ] (locationsFor v.locations path) != [ ]);
    ok =
      v:
      let
        found = locationsFor v.locations path;
      in
      lib.hasInfix emerg v.extraConfig
      || (found != [ ] && lib.all (k: good v.locations.${k}.extraConfig) found);
  in
  map (v: {
    assertion = ok v;
    message = "nginx would log the sign-in codes of ${url} when its backend fails: give the path a location with `${emerg} ${referrer}`.";
  }) (lib.filter answers vhosts)
) (lib.filter (lib.hasPrefix "https://") callbackURLs)
