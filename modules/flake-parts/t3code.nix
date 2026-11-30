{ lib, ... }: {
  perSystem = { pkgs, inputs', ... }: {
    # T3 Code (pkgs/t3code), as Dave's desktops build it
    # (modules/nixos/t3code.nix); x86_64-linux only.
    packages = lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
      t3code = pkgs.callPackage ../../pkgs/t3code { llmAgents = inputs'.llm-agents.packages; };
    };
  };
}
