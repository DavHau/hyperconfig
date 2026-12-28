# The getting-software skill and what it promises (../../modules/core/software.nix),
# offline, on one agent, alice, with the agents' hardening, on two hosts:
# `flaked` pins nixpkgs the way a flake-built NixOS does
# (nixpkgs.flake.source), `plain` takes the module's fallback (as a NixOS
# container does). On each: her config.yaml lists the skill's root; the
# global registry is a store file (`templates` resolves with no network);
# in a transient unit with the gateway unit's hardening and PATH, through a
# login shell as hermes' terminal runs it, as alice:
#   - `nix shell nixpkgs#hello -c hello`, `nix run nixpkgs#hello` and
#     `nix-build '<nixpkgs>' -A hello` work with no network,
#   - nix-locate finds hello's package in the prebuilt database,
#   - `, hello` (comma) picks hello without a terminal and runs it,
#   - `nix profile add` puts it on her profile, also after
#     adopt-nix-profile made one of a plain ~/.nix-profile directory,
#   - sudo stays refused (no new privileges).
# hello's output is in the VMs' stores (additionalPaths), so nothing is built.
{ pkgs, self }:
let
  inherit (pkgs) lib;
  hardenedRun = import ../hardening/run.nix { inherit lib; };

  node = extra: {
    imports = [
      self.nixosModules.core
      extra
    ];
    virtualisation.memorySize = 3072;
    virtualisation.cores = 2;
    virtualisation.additionalPaths = [ pkgs.hello ];

    services.hyperhermes = {
      pythonPackages = _: [ ];
      hardening.enable = true;
      agents.alice.uid = 1001;
    };

    # No network: nothing may wait on a substituter.
    nix.settings.substituters = lib.mkForce [ ];
  };
in
pkgs.testers.runNixOSTest {
  name = "hyperhermes-software";

  nodes.flaked = node { nixpkgs.flake.source = pkgs.path; };
  nodes.plain = node { };

  testScript =
    { nodes, ... }:
    let
      hh = nodes.plain.services.hyperhermes;
      skill = hh.software.skill;
      run = hardenedRun {
        inherit (hh.hardening) serviceConfig;
        user = "alice";
      };
    in
    ''
      import shlex

      def agent(m, cmd):
          """cmd as alice, through a login shell (as hermes' terminal), in a
          transient unit with the gateway's hardening and PATH."""
          path = m.succeed(
              "systemctl show -p Environment hermes-agent-alice.service | tr ' ' '\\n' | sed -n 's/^PATH=//p'"
          ).strip()
          assert path, "no PATH in the gateway unit"
          return (
              "${run} --pipe --wait --quiet --collect --setenv=HOME=/home/alice "
              + shlex.quote("--setenv=PATH=" + path)
              + " -- bash -lc " + shlex.quote(cmd) + " 2>&1"
          )

      for m in (flaked, plain):
          m.wait_for_unit("hermes-agent-alice.service")

          with subtest(f"{m.name}: alice's skill roots carry getting-software"):
              conf = m.succeed("cat ${self.lib.stateDir "alice"}/.hermes/config.yaml")
              # root's copy of the skill (core/agent-config.nix skillCopies)
              root = "${self.lib.skillsDir "alice"}/agent-skill-getting-software"
              assert root in conf, conf
              m.succeed(f"diff -r {root} ${skill}/share/skills")
              m.succeed(f"grep -q '^name: getting-software$' {root}/getting-software/SKILL.md")

          with subtest(f"{m.name}: registries local, nixpkgs pinned"):
              assert m.succeed("nix config show flake-registry").strip().startswith("/nix/store/")
              out = m.succeed(agent(m, "nix registry resolve nixpkgs"))
              assert "/nix/store/" in out, out
              out = m.succeed(agent(m, "nix registry resolve templates"))
              assert "github:" in out, out

          with subtest(f"{m.name}: nix shell, nix run and <nixpkgs> from nixpkgs, offline"):
              for cmd in ("nix shell nixpkgs#hello -c hello", "nix run nixpkgs#hello",
                          # <nixpkgs> (nix-shell, shell.nix): nix-shell -p
                          # itself would build stdenv, which offline can't;
                          # no $(...): systemd-run expands $ itself
                          "nix-build -o ~/hello-result '<nixpkgs>' -A hello && ~/hello-result/bin/hello"):
                  out = m.succeed(agent(m, cmd))
                  assert "Hello, world!" in out, (cmd, out)

          with subtest(f"{m.name}: nix-locate and comma with the prebuilt database"):
              out = m.succeed(agent(m, "nix-locate --minimal --whole-name --at-root /bin/hello"))
              assert "hello.out" in out.split(), out
              out = m.succeed(agent(m, ", hello </dev/null"))
              assert "Hello, world!" in out, out
              assert "picked hello" in out, out

          with subtest(f"{m.name}: a profile in her home"):
              m.succeed(agent(m, "nix profile add nixpkgs#hello"))
              out = m.succeed(agent(m, "hello"))
              assert "Hello, world!" in out, out

          with subtest(f"{m.name}: a hand-made ~/.nix-profile becomes a profile, its programs keep their paths"):
              m.succeed(agent(m, "rm ~/.nix-profile && mkdir -p ~/.nix-profile/bin ~/.local/bin && "
                                 "echo 'echo own-script' > ~/own.sh && chmod +x ~/own.sh && ln -s ~/own.sh ~/.nix-profile/bin/own && "
                                 "ln -s ../../own.sh ~/.nix-profile/bin/rel && ln -s ~/own.sh ~/.local/bin/local-own && "
                                 "ln -s ~/hello-result/bin/hello ~/.nix-profile/bin/hello && ln -s /nix/store/gone ~/.nix-profile/bin/gone"))
              m.fail(agent(m, "nix profile add nixpkgs#hello"))
              out = m.succeed(agent(m, "adopt-nix-profile"))
              assert "bin/gone is broken already" in out and "not protected" not in out, out
              m.succeed("test -L /home/alice/.nix-profile")
              m.succeed("rm /home/alice/hello-result")
              out = m.succeed(agent(m, "~/.nix-profile/bin/own; rel; local-own; nix profile list"))
              assert out.count("own-script") == 3 and "hello" in out, out
              m.fail("nix-store --delete ${pkgs.hello}")
              out = m.succeed(agent(m, "nix profile add nixpkgs#hello && adopt-nix-profile"))
              assert "nothing to do" in out, out

          with subtest(f"{m.name}: no root"):
              out = m.fail(agent(m, "/run/wrappers/bin/sudo -n true"))
              assert "no new privileges" in out, out
    '';
}
