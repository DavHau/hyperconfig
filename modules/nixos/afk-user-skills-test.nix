# A user's own skill in ~/.agents/skills (./afk.nix header) survives what
# rewrites the Nix-managed skills (spaces' relink unit on login, a switch,
# afk's preHook) and afk lists it, on the host and inside sbox (./sbox.nix
# binds it read-write; a skill the sandboxed agent writes reaches the host).
# Lists skills with `afk read skill://<x>`: no model call, no credentials.
{ pkgs, inputs }:
let
  nixSkill = pkgs.runCommand "agent-skill-nix-managed" { passthru.skillName = "nix-managed"; } ''
    mkdir -p $out/share/skills/nix-managed
    printf -- '---\nname: nix-managed\ndescription: linked by the relink unit\n---\nx\n' \
      > $out/share/skills/nix-managed/SKILL.md
  '';
in
pkgs.testers.runNixOSTest {
  name = "afk-user-skills";
  node.specialArgs = { inherit inputs; };
  nodes.machine = { pkgs, ... }: {
    imports = [
      ./afk.nix
      ./sbox.nix
      inputs.spaces.nixosModules.agent-harnesses
    ];
    virtualisation.memorySize = 3072;
    system.switch.enable = true;
    spaces.agentHarnesses = {
      enable = true;
      packages = [ ];
      skills = [ nixSkill ];
    };
    users.users.alice = {
      isNormalUser = true;
      linger = true;
    };
    environment.systemPackages = [ pkgs.git ];
  };

  testScript = ''
    import shlex

    def alice(cmd):
        return machine.succeed("su - alice -c " + shlex.quote(cmd))

    def skills(prefix=""):
        # omp answers an unknown skill with the list of every skill it found
        out = alice(f"cd ~/proj && {prefix} afk read skill://zz-none 2>&1 || true")
        assert "Available:" in out, out
        return out[out.index("Available:"):]

    machine.wait_for_unit("user@1000.service")
    machine.wait_until_succeeds("test -L /home/alice/.agents/skills/nix-managed")
    alice("mkdir -p ~/proj && cd ~/proj && git init -q .")

    with subtest("the user's own skill survives the relink unit, a switch and afk's preHook"):
        alice("mkdir -p ~/.agents/skills/mine && printf -- '---\\nname: mine\\ndescription: own\\n---\\nx\\n' > ~/.agents/skills/mine/SKILL.md")
        machine.succeed("systemctl --user -M alice@ restart spaces-agent-skills.service")
        machine.succeed("/run/current-system/bin/switch-to-configuration test")
        got = skills()
        for name in ["mine", "nix-managed", "external-scripts", "using-superpowers"]:
            assert name in got, (name, got)
        alice("test -f ~/.agents/skills/mine/SKILL.md && test -L ~/.agents/skills/nix-managed")

    with subtest("inside sbox: listed, and a skill written there persists on the host"):
        got = skills("sbox --")
        for name in ["mine", "nix-managed", "using-superpowers"]:
            assert name in got, (name, got)
        alice("cd ~/proj && sbox -- bash -c 'mkdir -p ~/.agents/skills/from-sbox && printf -- \"---\\nname: from-sbox\\ndescription: s\\n---\\nx\\n\" > ~/.agents/skills/from-sbox/SKILL.md'")
        alice("test -f ~/.agents/skills/from-sbox/SKILL.md")
        machine.succeed("systemctl --user -M alice@ restart spaces-agent-skills.service")
        assert "from-sbox" in skills(), skills()

    with subtest("a fresh user gets ~/.agents/skills from tmpfiles, so sbox binds it"):
        machine.succeed("useradd -m bob && loginctl enable-linger bob")
        machine.wait_for_unit("user@1001.service")
        machine.wait_until_succeeds("test -d /home/bob/.agents/skills")
  '';
}
