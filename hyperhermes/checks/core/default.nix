# Core end to end on one host with two agents, alice and bob, on the
# patched hermes package: both agents' gateway and dashboard units start;
# alice's secretEnv entry reaches her .env (owner-only, hers) and nobody
# else's, and a rotated value replaces the old one on restart; the .env
# of each of her named profiles gets the same hermes-native blocks
# (credentials and environment, ANTHROPIC_BASE_URL among them): a
# profile created while the gateway runs within seconds (also while the
# sync is already running, or while nothing watched), all of them
# again with the rotated value on restart, a stale hand-copied block
# replaced rather than duplicated, a symlinked .env or profile directory
# never followed, a tombstoned profile left alone, a key the profile sets
# itself kept over the copied block's (the rest of the blocks still
# arriving), bob's profiles getting none of alice's; a key in
# alice's dashboardDropEnv is gone from her .env once the dashboard
# restarts, while the others stay; the
# root-held dashboard forward of each agent answers its owner and root,
# while the other agent gets a reset, at the forward and at the backend
# behind it; the hermes-native chain is in place and hooked into OUTPUT;
# a `gateway run` beside alice's unit is refused, and the unit takes
# over from a stray gateway of her home instead of exiting 75 forever;
# the home's store plugin links (and their installer record) reach every
# profile, one made later included, while a profile's own plugin
# directory stays; a profileSkills skill is seeded once and never
# rewritten, a managed one rewritten on every sync; the .env is sourceable
# with a spaced value; alice's `remote` CLI lists her targets; one
# config merge covers the home's and the profiles' config.yaml, drops an
# MCP server whose store command is gone and keeps the owner's own, and
# the unit's start timeout fits a fleet-wide restart; the units get no
# MemoryHigh/MemoryMax, the gateways the host's MemoryLow (bob's, with
# residentMemory, MemoryMin and no swap), and config.yaml
# the transcript-shedding budget (host default, per-agent override) and
# the malloc arena cap.
# On demand (dashboardIdleExit, carol, a scripted model: ../resume's
# fake-llm.py and client.py): her dashboard does not run at boot (nor
# its boot starter, with no work pending); the first connection through
# her forward starts it and gets its answer; with no client it exits
# after the idle window, cleanly, and is not restarted; an open chat
# socket, a running turn, a background job (until its notice is
# delivered) and a subagent (until its result is) each keep it up; hermes-notify reaches her while it is down; a boot
# with an interrupted turn left starts it and the turn continues.
{ pkgs, self }:
let
  seededSkill = pkgs.writeTextDir "SKILL.md" "---\nname: notes\ndescription: seeded\n---\nseed v1\n";
  managedSkill = pkgs.writeTextDir "SKILL.md" "---\nname: tools\ndescription: managed\n---\nmanaged v1\n";
  fakePlugin = pkgs.writeTextDir "plugin.yaml" "name: hh-test-plugin\n";
  hlib = self.lib;
  secret = "/run/hh-secrets/alice-token";
  envOf = user: "${hlib.stateDir user}/.hermes/.env";
  confOf = user: "${hlib.stateDir user}/.hermes/config.yaml";
  profilesOf = user: "${hlib.stateDir user}/.hermes/profiles";
  baseUrl = "http://127.0.0.1:9/teamclaude";
  portOf = user: toString (hlib.dashboardPortFor user);
  backendOf = uid: toString (hlib.dashboardBackendBase + uid);
  # carol's on-demand dashboard: short idle window, scripted model.
  idleExit = 20;
  llmPort = 9999;
  llmRecord = "/var/lib/fake-llm/record";
  llmKey = "/run/hh-secrets/openai";
  carolHome = "${hlib.stateDir "carol"}/.hermes";
  python = pkgs.python3.withPackages (ps: [ ps.websockets ]);
in
pkgs.testers.runNixOSTest {
  name = "hyperhermes-core";

  # A container test (systemd-nspawn, no VM): nothing here needs a kernel
  # of its own; the owner-match rules are iptables-nft on the host kernel.
  containers.machine = {
    imports = [
      self.nixosModules.core
      ../container-pam.nix
      (import ../dashboard-token.nix [ "carol" ])
    ];

    services.hyperhermes = {
      # The agents' pip venv without the default data-science set: the
      # test needs the unit, not torch.
      pythonPackages = _: [ ];
      memoryLow = 128;
      agents.alice = {
        uid = 1001;
        secretEnv.HH_TEST_TOKEN = secret;
        environment.ANTHROPIC_BASE_URL = baseUrl;
        dashboardDropEnv = [ "HH_DROP_ME" ];
        environment.HH_SPACED = "openid profile email";
        environment.HH_PADDED = " padded value ";
        profileSkills.fresh = {
          notes.source = seededSkill;
          tools = {
            source = managedSkill;
            managed = true;
          };
        };
        remotes.box = {
          host = "alice@box.invalid";
          description = "a test target";
          scratch = "/scratch/alice";
          commands.hello = {
            prefix = [ "echo" ];
            help = "says hello";
          };
        };
      };
      agents.carol = {
        uid = 1003;
        dashboardIdleExit = idleExit;
        initialModel = {
          provider = "custom";
          base_url = "http://127.0.0.1:${toString llmPort}/v1";
          default = "fake-model";
        };
        environment.OPENAI_BASE_URL = "http://127.0.0.1:${toString llmPort}/v1";
        secretEnv.OPENAI_API_KEY = llmKey;
        settings.dashboard.shutdown_drain_seconds = 5;
      };
      agents.bob = {
        uid = 1002;
        memoryBudget = 800;
        residentMemory = 300;
        settings.agent.agent_cache = {
          memory_high_mb = 300;
          max_size = 64;
        };
      };
    };

    # A runtime secret file outside the store, as a deployment's secret
    # store provides one.
    systemd.tmpfiles.rules = [
      "d /run/hh-secrets 0700 root root - -"
      "f ${secret} 0400 root root - first-secret"
      "f ${llmKey} 0400 root root - fake-key"
    ];

    # Keeps alice's profile sync active after its last look, for as long as
    # /run/hh-hold-sync exists.
    systemd.services.hermes-profile-env-alice.serviceConfig.ExecStartPost =
      pkgs.writeShellScript "hold-sync" "while [ -e /run/hh-hold-sync ]; do sleep 0.1; done";

    systemd.services.fake-llm = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        StateDirectory = "fake-llm";
        ExecStart = "${pkgs.python3}/bin/python3 ${../resume/fake-llm.py} ${toString llmPort} ${llmRecord}";
      };
    };

    environment.systemPackages = [
      pkgs.curl
      pkgs.sqlite
    ];
  };

  testScript = ''
    def dial(user, port):
        # Any HTTP answer is a connection the forward admitted.
        return f"runuser -u {user} -- curl -sS -o /dev/null -w '%{{http_code}}' --max-time 10 http://127.0.0.1:{port}/"

    machine.wait_for_unit("hermes-firewall.service")
    for user in ("alice", "bob"):
        machine.wait_for_unit(f"hermes-agent-{user}.service")
        machine.wait_for_unit(f"hermes-dashboard-{user}.service")
        machine.wait_for_unit(f"hermes-dashboard-fwd-{user}.socket")

    with subtest("the firewall chain is in place"):
        machine.succeed("iptables -w -C OUTPUT -o lo -p tcp -m conntrack --ctstate NEW -j ${hlib.chain}")
        rules = machine.succeed("iptables -w -S ${hlib.chain}")
        for port in ("${portOf "alice"}", "${portOf "bob"}", "${backendOf 1001}", "${backendOf 1002}"):
            assert f"--dport {port} -m owner --uid-owner" in rules, (port, rules)

    with subtest("secretEnv lands in the owner's .env only"):
        machine.wait_until_succeeds("grep -qx 'HH_TEST_TOKEN=first-secret' ${envOf "alice"}")
        mode = machine.succeed("stat -c '%a %U' ${envOf "alice"}").strip()
        assert mode == "600 alice", mode
        machine.fail("grep -q HH_TEST_TOKEN ${envOf "bob"}")
        machine.fail("runuser -u bob -- cat ${envOf "alice"}")

    profiles = "${profilesOf "alice"}"

    import shlex

    def as_alice(cmd):
        return machine.succeed(f"runuser -u alice -- sh -c {shlex.quote(cmd)}")

    def write_as_alice(path, text):
        as_alice(f"printf %s {shlex.quote(text)} > {path}")

    def publish_profile(name, env_text=None, link=None):
        # As hermes does: build in a staging directory, rename it in.
        staging = f"{profiles}/.{name}.staging-1"
        as_alice(f"mkdir -p {staging} && touch {staging}/config.yaml")
        if env_text is not None:
            write_as_alice(f"{staging}/.env", env_text)
        if link is not None:
            as_alice(f"ln -s {link} {staging}/.env")
        as_alice(f"mv {staging} {profiles}/{name}")

    def blocks_once(env, token):
        for block in ("environment", "credentials"):
            n = machine.succeed(f"grep -c '^# BEGIN hermes-native {block}$' {env}").strip()
            assert n == "1", (env, block, n)
        machine.succeed(f"grep -qx 'HH_TEST_TOKEN={token}' {env}")
        machine.succeed(f"grep -qx 'ANTHROPIC_BASE_URL=${baseUrl}' {env}")
        assert machine.succeed(f"grep -c '^HH_TEST_TOKEN=' {env}").strip() == "1"

    with subtest("a profile created while the gateway runs gets the blocks"):
        for unit in ("path", "timer"):
            machine.succeed(f"systemctl is-active hermes-profile-env-alice.{unit}")
        # The sync ends cleanly without any profile.
        as_alice(f"mkdir -p {profiles}")
        machine.fail(f"ls -d {profiles}/*/")
        machine.succeed("systemctl start hermes-profile-env-alice.service")
        publish_profile("fresh", env_text="# Per-profile secrets\n")
        machine.wait_until_succeeds(f"grep -qx 'HH_TEST_TOKEN=first-secret' {profiles}/fresh/.env", timeout=10)
        blocks_once(f"{profiles}/fresh/.env", "first-secret")
        machine.succeed(f"grep -qx '# Per-profile secrets' {profiles}/fresh/.env")
        mode = machine.succeed(f"stat -c '%a %U' {profiles}/fresh/.env").strip()
        assert mode == "600 alice", mode
        # A profile without a .env yet gets one.
        publish_profile("bare")
        machine.wait_until_succeeds(f"grep -qx 'HH_TEST_TOKEN=first-secret' {profiles}/bare/.env", timeout=10)
        # A marker-less directory (a log write after a delete) is no
        # profile and is left alone.
        as_alice(f"mkdir {profiles}/ghost")
        publish_profile("later")
        machine.wait_until_succeeds(f"test -f {profiles}/later/.env", timeout=10)
        machine.fail(f"test -e {profiles}/ghost/.env")
        # One made by hand, its marker a moment after the directory.
        as_alice(f"mkdir {profiles}/byhand && sleep 1 && touch {profiles}/byhand/config.yaml")
        machine.wait_until_succeeds(f"grep -qx 'HH_TEST_TOKEN=first-secret' {profiles}/byhand/.env", timeout=10)

    # Once the sync is idle, with no run queued. Checked right then, not
    # waited for: any later change in profiles/ would run it again and hide
    # a missed one.
    idle = (
        "for u in hermes-profile-env-alice hermes-profile-env-alice-again; do "
        "until test \"$(systemctl show -p ActiveState --value $u.service)\" = inactive "
        "&& test -z \"$(systemctl show -p Job --value $u.service)\"; do sleep 0.1; done; done"
    )

    def sync_idle():
        machine.succeed(f"timeout 60 sh -c {shlex.quote(idle)}")

    def has_blocks_once_idle(name, first="true"):
        machine.succeed(
            f"{first} && timeout 60 sh -c {shlex.quote(idle)} && "
            f"grep -qx 'HH_TEST_TOKEN=first-secret' {profiles}/{name}/.env && "
            f"grep -q '${hlib.workspace "alice"}' {profiles}/{name}/config.yaml")

    with subtest("a profile created while the sync is already running gets the blocks"):
        sync_idle()
        machine.succeed("touch /run/hh-hold-sync")
        publish_profile("before")
        # The sync has done its work and is held before its end.
        machine.wait_until_succeeds(
            "systemctl show -p SubState --value hermes-profile-env-alice.service | grep -qx start-post", timeout=30)
        publish_profile("during")
        machine.fail(f"test -e {profiles}/during/.env")
        has_blocks_once_idle("during", first="rm /run/hh-hold-sync")

    with subtest("a profile created while nothing watched gets the blocks"):
        machine.succeed("systemctl stop hermes-profile-env-alice.path")
        publish_profile("unwatched")
        has_blocks_once_idle("unwatched", first="systemctl start hermes-profile-env-alice.path")
        # A switch starts the active targets again: that runs the sync, with
        # the path unit up all along.
        def last_run():
            return machine.succeed("systemctl show -p ExecMainStartTimestampMonotonic --value hermes-profile-env-alice.service")
        before = last_run()
        machine.succeed("systemctl start multi-user.target")
        sync_idle()
        assert last_run() != before, before

    with subtest("bob's profiles get his blocks, none of alice's"):
        bob_profiles = "${profilesOf "bob"}"
        machine.succeed(f"runuser -u bob -- sh -c 'mkdir -p {bob_profiles}/.p.staging && touch {bob_profiles}/.p.staging/config.yaml && mv {bob_profiles}/.p.staging {bob_profiles}/p'")
        machine.wait_until_succeeds(f"test -f {bob_profiles}/p/.env", timeout=10)
        machine.fail(f"grep -rq -e HH_TEST_TOKEN -e first-secret {bob_profiles}")

    with subtest("a profile's own key wins over the copied block's"):
        publish_profile("mine", env_text="HH_TEST_TOKEN=own-token\n")
        machine.wait_until_succeeds(f"grep -qx 'ANTHROPIC_BASE_URL=${baseUrl}' {profiles}/mine/.env", timeout=10)
        blocks_once(f"{profiles}/mine/.env", "own-token")
        machine.fail(f"grep -q first-secret {profiles}/mine/.env")

    with subtest("a tombstoned profile is left alone"):
        as_alice(f"mkdir -p {profiles}/.deleted && echo deleted > {profiles}/.deleted/gone")
        publish_profile("gone")
        publish_profile("trigger2")
        machine.wait_until_succeeds(f"test -f {profiles}/trigger2/.env", timeout=10)
        machine.fail(f"test -e {profiles}/gone/.env")

    with subtest("a symlinked profile .env is not followed"):
        write_as_alice("/home/alice/target", "untouched")
        publish_profile("linked", link="/home/alice/target")
        publish_profile("trigger")
        machine.wait_until_succeeds(f"test -f {profiles}/trigger/.env", timeout=10)
        machine.succeed(f"test -L {profiles}/linked/.env")
        assert machine.succeed("cat /home/alice/target") == "untouched"

    with subtest("a symlinked profile directory is not followed"):
        as_alice("mkdir -p /home/alice/elsewhere && touch /home/alice/elsewhere/config.yaml")
        as_alice(f"ln -s /home/alice/elsewhere {profiles}/symdir")
        publish_profile("trigger3")
        machine.wait_until_succeeds(f"test -f {profiles}/trigger3/.env", timeout=10)
        machine.fail("test -e /home/alice/elsewhere/.env")

    # What a hand copy of the blocks left in a profile, plus a key core
    # drops and one of the user's.
    write_as_alice(
        f"{profiles}/fresh/.env",
        "KEEP_ME=1\n"
        "# BEGIN hermes-native credentials\nHH_TEST_TOKEN=stale\n# END hermes-native credentials\n"
        "# BEGIN hermes-native environment\nANTHROPIC_BASE_URL=https://api.anthropic.com\n# END hermes-native environment\n"
        "PYTHONPATH=/x\n",
    )

    with subtest("a rotated secret replaces the old one on restart"):
        machine.succeed("printf second-secret > ${secret}")
        machine.succeed("systemctl restart hermes-agent-alice.service")
        machine.wait_until_succeeds("grep -qx 'HH_TEST_TOKEN=second-secret' ${envOf "alice"}")
        machine.fail("grep -q first-secret ${envOf "alice"}")
        assert machine.succeed("grep -c '^HH_TEST_TOKEN=' ${envOf "alice"}").strip() == "1"
        for name in ("fresh", "bare", "later", "trigger", "byhand", "trigger2", "trigger3"):
            env = f"{profiles}/{name}/.env"
            blocks_once(env, "second-secret")
            machine.fail(f"grep -q -e first-secret -e stale -e api.anthropic.com -e PYTHONPATH {env}")
        # A stale hand-copied block is replaced, not duplicated.
        machine.succeed(f"grep -qx KEEP_ME=1 {profiles}/fresh/.env")
        assert machine.succeed("cat /home/alice/target") == "untouched"
        # The profile's own key survives the rotation, too.
        blocks_once(f"{profiles}/mine/.env", "own-token")
        machine.fail(f"grep -q -e first-secret -e second-secret {profiles}/mine/.env")
        machine.fail(f"test -e {profiles}/gone/.env")
        machine.fail("test -e /home/alice/elsewhere/.env")
        machine.fail(f"ls {profiles}/*/.env.hyperhermes-*")

    with subtest("the .env is sourceable, spaced values quoted"):
        machine.succeed("grep -qx \"HH_SPACED='openid profile email'\" ${envOf "alice"}")
        out = as_alice("set -a; . ${envOf "alice"}; set +a; printf '%s|%s' \"$HH_SPACED\" \"$HH_TEST_TOKEN\"")
        assert out == "openid profile email|second-secret", out
        machine.succeed("grep -qx \"HH_PADDED='padded value'\" ${envOf "alice"}")
        out = as_alice(f"set -a; . {profiles}/fresh/.env; set +a; printf %s \"$HH_SPACED\"")
        assert out == "openid profile email", out

    with subtest("one config merge: home and profiles, stale store MCP servers dropped"):
        # The unit's start timeout fits a fleet-wide restart (agents.nix).
        t = machine.succeed("systemctl show -p TimeoutStartUSec --value hermes-agent-alice.service").strip()
        assert t == "10min", t
        home_config = "${hlib.stateDir "alice"}/.hermes/config.yaml"
        gone = "/nix/store/00000000000000000000000000000000-hermes-gone-mcp"
        live = "${pkgs.coreutils}/bin/true"
        servers = (
            "mcp_servers:\n"
            f"  stale:\n    command: {gone}\n    args: []\n"
            "  mine:\n    command: /home/alice/bin/my-mcp\n"
            "  remote:\n    url: http://127.0.0.1:9/mcp\n"
            f"  live:\n    command: {live}\n"
            f"  argonly:\n    command: /home/alice/bin/run\n    args: [{gone}/x]\n"
        )
        # The whole home config.yaml: the merge puts the Nix settings back.
        write_as_alice(home_config, servers)
        write_as_alice(f"{profiles}/fresh/config.yaml", "own_key: kept\n" + servers)
        # A mode of the owner's own survives the rewrite.
        as_alice(f"chmod 640 {profiles}/fresh/config.yaml")
        # bare's config.yaml goes: a profile without one is left alone.
        as_alice(f"rm {profiles}/bare/config.yaml")
        machine.succeed("systemctl restart hermes-agent-alice.service")
        for cfg in (home_config, f"{profiles}/fresh/config.yaml"):
            text = machine.succeed(f"cat {cfg}")
            assert gone + "\n" not in text and "stale:" not in text, (cfg, text)
            for kept in ("mine:", "/home/alice/bin/my-mcp", "remote:", "http://127.0.0.1:9/mcp", "live:", live, "argonly:"):
                assert kept in text, (cfg, kept, text)
            # The Nix settings reached it (core sets the terminal's cwd).
            assert "${hlib.workspace "alice"}" in text, (cfg, text)
        assert "own_key: kept" in machine.succeed(f"cat {profiles}/fresh/config.yaml")
        machine.fail(f"test -e {profiles}/bare/config.yaml")
        machine.wait_until_succeeds("journalctl -u hermes-agent-alice.service | grep -c \"dropped MCP server 'stale'\"", timeout=10)
        assert machine.succeed(f"stat -c '%a %U' {profiles}/fresh/config.yaml").strip() == "640 alice"
        machine.succeed(f"test -z \"$(find ${hlib.stateDir "alice"}/.hermes {profiles}/fresh -maxdepth 1 -name '.config.yaml.*')\"")
        as_alice(f"touch {profiles}/bare/config.yaml")

    with subtest("profiles get the home's store plugins and their record"):
        plugins = "${hlib.stateDir "alice"}/.hermes/plugins"
        as_alice(f"ln -sfn ${fakePlugin} {plugins}/hh-test")
        as_alice(f"printf '%s' '{{\"hh-test\": {{\"pinned\": true}}}}' > {plugins}/.install-metadata.json")
        # bare has no plugins/; later holds its own install of the name.
        as_alice(f"mkdir -p {profiles}/fresh/plugins/own && mkdir -p {profiles}/later/plugins/hh-test")
        # A link of the profile's own (a dev checkout) stays, too.
        as_alice(f"mkdir -p {profiles}/trigger/plugins && ln -s /home/alice/dev {profiles}/trigger/plugins/hh-test")
        machine.succeed("systemctl restart hermes-agent-alice.service")
        for p in ("fresh", "bare", "byhand"):
            machine.succeed(f"test \"$(readlink {profiles}/{p}/plugins/hh-test)\" = ${fakePlugin}")
            machine.succeed(f"${pkgs.jq}/bin/jq -e '.\"hh-test\".pinned' {profiles}/{p}/plugins/.install-metadata.json")
        machine.succeed(f"test -d {profiles}/fresh/plugins/own")
        machine.succeed(f"test -d {profiles}/later/plugins/hh-test -a ! -L {profiles}/later/plugins/hh-test")
        machine.succeed(f"test \"$(readlink {profiles}/trigger/plugins/hh-test)\" = /home/alice/dev")
        # A profile created afterwards (hermes profile create) gets them too.
        publish_profile("newer")
        machine.wait_until_succeeds(f"test \"$(readlink {profiles}/newer/plugins/hh-test)\" = ${fakePlugin}", timeout=10)
        machine.fail(f"ls -A {profiles}/*/plugins/ | grep -q hyperhermes")

    with subtest("profileSkills: seeded once, managed rewritten"):
        skills = f"{profiles}/fresh/skills"
        machine.succeed(f"grep -qx 'seed v1' {skills}/notes/SKILL.md")
        machine.succeed(f"grep -qx 'managed v1' {skills}/tools/SKILL.md")
        assert machine.succeed(f"stat -c '%a %U' {skills}/notes/SKILL.md").strip() == "600 alice"
        # Only profile `fresh` gets them.
        machine.fail(f"test -e {profiles}/bare/skills/notes")
        # The agent's own edits and files.
        write_as_alice(f"{skills}/notes/SKILL.md", "agent's lessons\n")
        write_as_alice(f"{skills}/tools/SKILL.md", "agent's edit\n")
        write_as_alice(f"{skills}/tools/extra.md", "agent's file\n")
        machine.succeed("systemctl restart hermes-agent-alice.service")
        assert machine.succeed(f"cat {skills}/notes/SKILL.md") == "agent's lessons\n"
        machine.succeed(f"grep -qx 'managed v1' {skills}/tools/SKILL.md")
        machine.succeed(f"grep -qx \"agent's file\" {skills}/tools/extra.md")
        # A seeded skill the agent deleted is seeded again (absent = seed).
        as_alice(f"rm -r {skills}/notes")
        machine.succeed("systemctl restart hermes-agent-alice.service")
        machine.succeed(f"grep -qx 'seed v1' {skills}/notes/SKILL.md")

    with subtest("alice's remote CLI lists her targets"):
        def unit_path(user):
            env = machine.succeed(f"systemctl show -p Environment --value hermes-agent-{user}.service").split()
            return next(e for e in env if e.startswith("PATH=")).split("=", 1)[1]
        out = as_alice(f"PATH={unit_path('alice')} remote list")
        assert "box\talice@box.invalid" in out and "commands: hello" in out, out
        out = as_alice(f"PATH={unit_path('alice')} remote box help")
        assert "says hello" in out, out
        machine.fail(f"PATH={unit_path('bob')} command -v remote")
        # by a fixed path: a new build of the CLI must not restart the units
        assert "/etc/hyperhermes/tools/alice/bin" in unit_path("alice").split(":"), unit_path("alice")
        assert "/etc/hyperhermes/tools/bob/bin" not in unit_path("bob").split(":"), unit_path("bob")

    with subtest("memory: no soft caps, the gateways' reservation, the shedding budget and the arena cap"):
        def prop(unit, p):
            return machine.succeed(f"systemctl show -p {p} --value {unit}").strip()
        for unit in ("hermes-agent-alice", "hermes-dashboard-alice", "hermes-agent-bob", "hermes-dashboard-bob"):
            assert prop(unit, "MemoryHigh") == "infinity", unit
            assert prop(unit, "MemoryMax") == "infinity", unit
        assert prop("hermes-agent-alice", "MemoryLow") == str(128 * 1024 * 1024)
        assert prop("hermes-dashboard-alice", "MemoryLow") == "0"
        assert prop("hermes-agent-bob", "MemoryMin") == str(300 * 1024 * 1024)
        assert prop("hermes-agent-bob", "MemorySwapMax") == "0"
        assert prop("hermes-agent-alice", "MemoryMin") == "0"
        assert prop("hermes-agent-alice", "MemorySwapMax") == "infinity"
        # (The container test's cgroup has no memory controller delegated, so
        # memory.high itself is not there to read.)
        # bob's own memory_high_mb wins over the one from his memoryBudget.
        for conf_file, budget in (("${confOf "alice"}", 499), ("${confOf "bob"}", 300)):
            conf = machine.succeed(f"cat {conf_file}")
            assert "malloc_arena_max: 2" in conf, conf
            assert f"memory_high_mb: {budget}" in conf, conf
        assert "max_size: 64" in machine.succeed("cat ${confOf "bob"}")

    with subtest("dashboardDropEnv keys are dropped before the dashboard starts"):
        machine.succeed("runuser -u alice -- sh -c 'echo HH_DROP_ME=x >> ${envOf "alice"}'")
        machine.succeed("systemctl restart hermes-dashboard-alice.service")
        machine.wait_for_unit("hermes-dashboard-alice.service")
        machine.fail("grep -q '^HH_DROP_ME=' ${envOf "alice"}")
        machine.succeed("grep -qx 'HH_TEST_TOKEN=second-secret' ${envOf "alice"}")

    with subtest("the dashboard forward admits its owner and root"):
        for user in ("alice", "bob"):
            port = "${portOf "alice"}" if user == "alice" else "${portOf "bob"}"
            machine.wait_until_succeeds(f"{dial(user, port)} | grep -qv '^000$'", timeout=180)
        machine.succeed(f"{dial('root', '${portOf "alice"}')} | grep -qv '^000$'")

    with subtest("the other agent is refused at the forward and the backend"):
        machine.fail(dial("bob", "${portOf "alice"}"))
        machine.fail(dial("bob", "${backendOf 1001}"))
        machine.fail(dial("alice", "${portOf "bob"}"))
        machine.fail(dial("alice", "${backendOf 1002}"))

    # Only the unit runs alice's gateway (modules/core/reap-stray-gateway.py,
    # patches/hermes-gateway-managed-unit-only.patch).
    def gateway_pids():
        return machine.succeed("pgrep -u alice -f 'bin/hermes gateway' || true").split()

    with subtest("a gateway started beside the unit is refused"):
        out = machine.fail("runuser -u alice -- hermes gateway run --force 2>&1")
        assert "managed by the systemd unit hermes-agent-alice.service" in out, out

    with subtest("the unit takes over from a stray gateway of its home"):
        import re
        exec_start = machine.succeed("systemctl show -p ExecStart --value hermes-agent-alice.service")
        m = re.search(r"(/nix/store/\S+/bin/hermes) gateway", exec_start)
        assert m is not None, exec_start
        hermes = m.group(1)
        lock = "${hlib.stateDir "alice"}/.hermes/gateway.lock"
        machine.succeed("systemctl stop hermes-agent-alice.service")
        # A stopped unit is named as such, with the command that starts it
        # (the package's hermes: the shim refuses a stopped unit itself).
        out = machine.fail(
            "runuser -u alice -- env HOME=/home/alice HERMES_HOME=${hlib.stateDir "alice"}/.hermes "
            "HERMES_GATEWAY_MANAGED_UNIT=hermes-agent-alice.service "
            "HERMES_GATEWAY_MANAGED_HOME=${hlib.stateDir "alice"}/.hermes "
            f"{hermes} gateway run 2>&1")
        # The gateway's SIGTERM exit can leave the unit "failed" rather
        # than "inactive"; either way the hint names the start command.
        assert "As root: systemctl " in out and "systemctl start hermes-agent-alice.service" in out, out
        # What a cron worker spawned while the unit restarted, before the
        # patch: a gateway of alice's home outside the unit, here without
        # HERMES_GATEWAY_MANAGED_UNIT (an older hermes, or the var unset).
        machine.succeed(
            "systemd-run --unit=stray-gateway --uid=alice --gid=users "
            "-p WorkingDirectory=${hlib.workspace "alice"} "
            "-E HOME=/home/alice -E HERMES_HOME=${hlib.stateDir "alice"}/.hermes "
            f"{hermes} gateway run --idle-exit"
        )
        # It holds the home's gateway lock: what made the unit exit 75.
        machine.wait_until_succeeds(
            f"p=$(grep -o '\"pid\": [0-9]*' {lock} | grep -o '[0-9]*$') && grep -q stray-gateway.service /proc/$p/cgroup",
            timeout=180)
        restarts = machine.succeed("systemctl show -p NRestarts --value hermes-agent-alice.service").strip()
        machine.succeed("systemctl start hermes-agent-alice.service")
        machine.wait_until_fails("systemctl is-active stray-gateway.service", timeout=60)
        machine.wait_for_unit("hermes-agent-alice.service")
        machine.sleep(20)
        after = machine.succeed("systemctl show -p NRestarts --value hermes-agent-alice.service").strip()
        assert int(after) <= int(restarts), (restarts, after)
        main = machine.succeed("systemctl show -p MainPID --value hermes-agent-alice.service").strip()
        assert gateway_pids() == [main], (gateway_pids(), main)
        # grep -c, not -q: -q exits at the first match, and journalctl, still
        # writing, then fails the pipe with SIGPIPE (exit 141).
        machine.wait_until_succeeds("journalctl -u hermes-agent-alice.service | grep -c 'taking over from a stray gateway'", timeout=10)

    # ---- carol: the on-demand dashboard (dashboardIdleExit) ----
    carol = "hermes-dashboard-carol.service"
    carol_port = "${portOf "carol"}"
    carol_backend = "http://127.0.0.1:${backendOf 1003}"

    def state(unit=carol):
        return machine.succeed(f"systemctl show -p ActiveState --value {unit}").strip()

    def carol_pid():
        return machine.succeed(f"systemctl show -p MainPID --value {carol}").strip()

    def client(*args):
        quoted = " ".join(f"'{a}'" for a in args)
        return machine.succeed(
            f"runuser -u carol -- env HERMES_DASHBOARD_SESSION_TOKEN=file:/run/hh-dash-token/carol ${python}/bin/python3 ${../resume/client.py} http://127.0.0.1:{carol_port} {quoted}"
        ).strip().splitlines()[-1]

    def record(scenario):
        out = machine.succeed("cat ${llmRecord} 2>/dev/null || true")
        return [r["step"] for r in map(json.loads, out.splitlines()) if r["scenario"] == scenario]

    def wait_step(scenario, step, timeout=120):
        machine.wait_until_succeeds(
            f"grep -q '\"scenario\": \"{scenario}\", \"step\": \"{step}\"' ${llmRecord}", timeout=timeout)

    exits = {"n": 0}

    def idle_exited():
        # The dashboard's own idle exit (one more of its log lines; hermes logs to
        # $HERMES_HOME/logs), cleanly: inactive, not failed.
        exits["n"] += 1
        machine.wait_until_succeeds(f"systemctl show -p ActiveState --value {carol} | grep -qx inactive", timeout=240)
        assert machine.succeed(f"systemctl show -p Result --value {carol}").strip() == "success"
        # (Its status 80 is no restart: stays_down after it, with Restart=always and
        # RestartSec=5. systemd unloads the unreferenced inactive unit, so its
        # ExecMainStatus/NRestarts are gone by now.)
        n = int(machine.succeed(
            "cat ${carolHome}/logs/agent.log | grep -c 'exiting (dashboard.idle_exit_seconds)' || true").strip())
        assert n == exits["n"], (n, exits["n"])

    def stays_up_while(what, seconds):
        # Well past the idle window: still the same process.
        pid = carol_pid()
        for _ in range(seconds):
            assert state() == "active" and carol_pid() == pid, (what, state(), carol_pid(), pid)
            time.sleep(1)

    def stays_down(seconds):
        for _ in range(seconds):
            assert state() == "inactive", state()
            time.sleep(1)

    import json
    import time
    machine.wait_for_unit("fake-llm.service")

    with subtest("on demand: not started at boot, nor by its boot starter with no work pending"):
        machine.wait_for_unit("hermes-agent-carol.service")
        machine.wait_for_unit("hermes-dashboard-fwd-carol.socket")
        # The starter ran (its condition said no) and started nothing.
        machine.wait_until_succeeds(
            "journalctl -u hermes-dashboard-pending-carol.service -o cat | grep -c 'no pending work'", timeout=120)
        assert state() == "inactive", state()
        unit = machine.succeed(f"systemctl cat {carol}")
        assert "RestartPreventExitStatus=80" in unit and "SuccessExitStatus=80" in unit, unit
        assert "idle_exit_seconds: ${toString idleExit}" in machine.succeed("cat ${carolHome}/config.yaml")
        # alice's stays always on.
        assert "Restart=always" in machine.succeed("systemctl cat hermes-dashboard-alice.service")

    with subtest("the first connection through the forward starts it and gets the answer"):
        code = machine.succeed(
            f"runuser -u carol -- curl -sS -o /dev/null -w '%{{http_code}}' --max-time 150 http://127.0.0.1:{carol_port}/")
        assert code == "200", code
        assert state() == "active"
        # Another uid still gets a reset and starts nothing it could use.
        machine.fail(dial("bob", carol_port))

    with subtest("with no client it exits after the idle window and stays down"):
        idle_exited()
        stays_down(10)

    with subtest("any other exit, a clean one included, restarts it"):
        machine.succeed(f"runuser -u carol -- curl -sf -o /dev/null --max-time 150 http://127.0.0.1:{carol_port}/")
        pid = carol_pid()
        machine.succeed(f"kill -TERM {pid}")  # not systemd's stop: e.g. the agent's own kill
        machine.wait_until_succeeds(
            f"test \"$(systemctl show -p MainPID --value {carol})\" -ne 0 && "
            f"test \"$(systemctl show -p MainPID --value {carol})\" -ne {pid}", timeout=60)
        idle_exited()

    with subtest("the agents' units deny binds in the backend window but their own port"):
        # Enforced by cgroup bind hooks, which a container test cannot attach:
        # ../hardening squats a stopped backend port in a VM.
        for unit in ("hermes-agent-bob.service", "hermes-dashboard-bob.service"):
            props = machine.succeed(f"systemctl show -p SocketBindDeny,SocketBindAllow {unit}")
            assert "${backendOf 1002}" in props and "${backendOf 1001}-${backendOf 1003}" in props, props
        assert "SocketBindAllow=tcp:${backendOf 1002}" in machine.succeed("systemctl cat user-1002.slice")

    with subtest("an open chat socket keeps it up; it exits once the client left"):
        hold = machine.execute(
            f"runuser -u carol -- env HERMES_DASHBOARD_SESSION_TOKEN=file:/run/hh-dash-token/carol ${python}/bin/python3 ${../resume/client.py} http://127.0.0.1:{carol_port} hold 60 "
            ">/tmp/hold.out 2>&1 &")
        machine.wait_until_succeeds(f"systemctl show -p ActiveState --value {carol} | grep -qx active", timeout=150)
        stays_up_while("open chat socket", ${toString (idleExit + 25)})
        machine.wait_until_succeeds("grep -q held /tmp/hold.out", timeout=60)
        idle_exited()

    with subtest("an idle keep-alive client neither keeps it up nor starts it again"):
        # One request on a kept-alive connection, then the client sits on the socket.
        keep = ("import socket,sys,time; s=socket.create_connection((\"127.0.0.1\", int(sys.argv[1]))); "
                "s.sendall(b\"GET / HTTP/1.1\\r\\nHost: 127.0.0.1\\r\\nConnection: keep-alive\\r\\n\\r\\n\"); "
                "print(s.recv(12), flush=True); time.sleep(int(sys.argv[2]))")
        machine.execute(f"runuser -u carol -- ${python}/bin/python3 -c '{keep}' {carol_port} ${toString (idleExit * 4 + 60)} "
                        ">/tmp/keep.out 2>&1 &")
        machine.wait_until_succeeds("grep -q 'HTTP/1.1 ' /tmp/keep.out", timeout=150)
        idle_exited()
        stays_down(15)
        machine.succeed("pgrep -u carol -f 'create_connection'")
        machine.succeed("pkill -u carol -f 'create_connection' || true")

    with subtest("a running turn keeps it up until it completes"):
        sid = client("start", "TURN-TEST", "sleep 70; echo ran >> /tmp/turn.count")
        wait_step("TURN-TEST", "tool-call")
        stays_up_while("running turn", ${toString (idleExit + 25)})
        wait_step("TURN-TEST", "after-tool", timeout=120)
        assert machine.succeed("cat /tmp/turn.count").strip() == "ran"
        idle_exited()

    with subtest("a background job keeps it up until it ended and was reported"):
        # notify_on_complete: the job's session stays open for its notice. (One that asked
        # for none dies with its session, which hermes closes 20 s after the client left,
        # dashboard on demand or not.)
        sid = client("start", "BG-TEST", "sleep 70; echo bg >> /tmp/bg.count")
        wait_step("BG-TEST", "after-tool")
        machine.wait_until_succeeds("pgrep -u carol -xf 'sleep 70'")
        stays_up_while("background job", ${toString (idleExit + 25)})
        wait_step("BG-NOTICE", "exited", timeout=120)
        assert machine.succeed("cat /tmp/bg.count").strip() == "bg"
        idle_exited()

    with subtest("a subagent keeps it up until its result reached the parent"):
        sid = client("start", "DELEG-TEST", "CHILD-TEST sleep 70")
        wait_step("CHILD-TEST", "tool-call")
        # the parent's turn has ended: only the subagent runs
        wait_step("DELEG-TEST", "after-tool")
        stays_up_while("subagent", ${toString (idleExit + 25)})
        wait_step("CHILD-TEST", "after-tool", timeout=120)
        wait_step("DELEGATION-RESULT", "result", timeout=120)
        idle_exited()

    with subtest("hermes-notify reaches it while it is down"):
        assert state() == "inactive"
        out = machine.succeed("echo 'NOTIFY-TEST true' | hermes-notify carol --from tester -")
        assert "delivery=" in out, out
        wait_step("NOTIFY-TEST", "tool-call", timeout=120)

    with subtest("a boot with an interrupted turn starts it and the turn continues"):
        machine.wait_until_succeeds(f"systemctl show -p ActiveState --value {carol} | grep -qx inactive", timeout=240)
        sid = client("start", "BOOT-TEST", "sleep 300; echo ran >> /tmp/boot.count")
        wait_step("BOOT-TEST", "tool-call")
        machine.succeed(f"systemctl stop {carol}")
        machine.succeed("grep -q . ${carolHome}/desktop/interrupted_turns.json")
        # what a boot does: the starter's check, then (pending work) the start
        machine.succeed("systemctl restart hermes-dashboard-pending-carol.service")
        machine.wait_until_succeeds(
            "journalctl -u hermes-dashboard-pending-carol.service -o cat | grep -c 'pending work, starting'", timeout=60)
        wait_step("BOOT-TEST", "resume", timeout=180)
  '';
}
