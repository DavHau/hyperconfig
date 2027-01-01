# The NixOS test module behind `<check>.only.<section>` (./default.nix).
{
  config,
  lib,
  hostPkgs,
  ...
}:
let
  # as `slug` in ./select.py
  slug =
    name:
    lib.toLower (
      lib.concatStringsSep "-" (
        lib.filter (x: lib.isString x && x != "") (builtins.split "[^a-zA-Z0-9]+" name)
      )
    );
  sections = lib.unique (
    lib.filter (s: s != "") (
      map (m: slug (lib.head m)) (
        lib.filter lib.isList (
          # as NAME in ./select.py
          builtins.split "subtest\\([[:space:]]*f?\"([^\"]*)\"" (
            builtins.unsafeDiscardStringContext config.testScriptString
          )
        )
      )
    )
  );
  partial = config.only != [ ];
in
{
  options.only = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    description = "The sections to run; empty: all, which alone is the check.";
  };
  options.name = lib.mkOption {
    apply = name: if partial then "PARTIAL-${name}" else name;
  };

  config = lib.mkMerge [
    {
      passthru.only = lib.genAttrs sections (
        section: config.passthru.extend { modules = [ { only = [ section ]; } ]; }
      );
    }
    (lib.mkIf partial {
      # (an import that only a left-out section uses is no mistake)
      skipLint = true;
      driverConfiguration.test_script = lib.mkForce (
        hostPkgs.runCommand "test-script-partial" { nativeBuildInputs = [ hostPkgs.python3 ]; } ''
          python3 -P ${./select.py} ${hostPkgs.writeText "test-script" config.testScriptString} ${lib.escapeShellArgs config.only} > $out
        ''
      );
    })
  ];
}
