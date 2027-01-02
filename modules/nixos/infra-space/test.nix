# ./default.nix on two members and ./fleet-access.nix on a third machine:
# memberA and memberB stand in for som and amy, each with the container;
# managed is any clan machine, its sshd reading only
# /etc/ssh/authorized_keys.d/%u as vit's does. The mesh is the test VLAN
# (members' addresses: their primary v6, meshInterface eth1), so the path
# is the production one: masqueraded v6 out of one host, the other host's
# socket proxy into its guest. Covered: each container reaches the other
# with `ssh infra-space-<other>` and root on managed (host key by the CA's
# certificate), without a prompt; the credentials sit in
# /run/infra-space/secrets, 0400 infra, on the guest's own /run; `nix
# build` works as infra; the guest sshd answers on the mesh address only;
# both clones (hyperconfig, the secrets repo) fail softly without GitHub.
# The clan vars store, with a bare repo in memberB's guest as GitHub and a
# stub as the real clan-cli (no-op, or committing slowly or in a burst;
# the wrapper itself is the production one): only the `clan` wrapper sets
# CLAN_AGE_STORE_DIR (not a login shell, not the push unit) and hands it
# to clan; hyperconfig's devshell clan (../../../tools/clan-system, its
# clan-cli a failing stub), first on PATH as direnv puts it, runs the
# wrapper: reads unlocked, writes under the sync's lock (waiting for it),
# pulled and pushed; on the host (no wrapper) it runs its own clan-cli;
# the wrapper pushes a local commit; an upstream commit to the same file
# makes it fail with the conflicting file and the runbook, no rebase left
# in progress and the local commit intact, and the runbook
# (./hermes-skill/SKILL.md) resolves it; a failed infra-space-secrets-push
# makes it refuse, pointing at the unit's journal, until infra starts the
# unit again; the path unit pushes a commit on its own, and, fired by
# clan's commits mid-run, leaves the store to the run (whose push takes
# them up) instead of failing on clan's half-written store or timing out
# waiting for it; a burst of clan's commits (more starts than systemd's
# default limit) fails neither the push unit nor the path unit, which
# keeps watching. On memberA (som, buildOnHost) the wrapper hands `clan
# machines update` to the stub with `--build-host localhost` unless the
# caller named a build host, and leaves other subcommands, and memberB's,
# as they are. Each member has a software TPM: infra makes its age
# identity on it in the guest and decrypts with it; `tenant` on the host
# can neither read that identity nor, with a copy, use it (no access to
# the TPM); with the ACL stripped, a restart of the container without any
# udev event gives infra its TPM back, as a switch on a booted host must.
# The members run networkd as som and amy do: it keeps off the veth, also
# across a restart. managed also plays a LAN peer routing to a member's
# guest net: refused on sshd and on a host-only guest service the guest's
# firewall opened, which the host itself reaches. afk (../spaces/afk.nix) runs as
# infra, `p0-api-key`, `teamclaude-api-key` and `openrouter-api-key` print
# the credentials, and web_search, fetch and browser stay off even against
# infra's own config.yml.
#
# hermes (./hermes.nix) in memberA's container only (som), with a stub
# model instead of p0: the gateway runs as infra; .env, config.yaml and
# plugins/ are not writable by infra; every platform's toolsets, as
# hermes' own config resolution in its venv computes them in the
# gateway's environment, are exactly the allowlist, and the cli agent's
# tools are exactly theirs, with the desktop app's only in its own sessions;
# `hermes chat` answers through the stub with the p0 credential; memory and
# execute_code do a real call each in the hardened gateway, vision_analyze
# loads a file and refuses internal URLs, and a cell a restart cuts off is
# not run twice; the bundled `maps` (core's) stays disabled next to
# the module's list, and of the package's bundled skills and the infra
# skill only the module's allowlist stays enabled (and hermes' essential
# hermes-agent, kept off the raw list as well), in hermes' own
# resolution; skills_list offers none of the others, and skill_view
# serves every skill it offers. memberB (amy) is the plain backup: no
# hermes unit in its guest. memberA also plays som with the dashboard
# (./dashboard.nix): its nginx vhost answers from the host, gated by
# hermes' OIDC login (its issuer a loopback stand-in in the guest,
# ./test-oidc.py, which also signs sessions for the secret page's tests),
# the guest's dashboard port is refused to a LAN peer, and memberB (amy)
# has none. A user on a member (`tenant`) reaches no port of its guest,
# nginx only the dashboard's; root and the sshd forward still do.
#
# ./test-keys is test-only material: infra-space(.pub) the shared
# identity, brief(.pub) the morning brief's key to edi (managed plays
# edi's fleet-brief user, with ../telegram-send/dispatch.sh and a stub
# root helper), hostkey-member{A,B}(.pub) the guests' host keys, managed-host
# with managed-host-cert.pub signed by ca.pub (the stand-in for the clan
# sshd CA; its private half was discarded after signing).
{
  pkgs,
  inputs,
}:
let
  inherit (pkgs) lib;
  keys = ./test-keys;
  daemonTest = import ../spaces/test-daemon.nix { inherit pkgs; };
  pub = file: lib.trim (builtins.readFile (keys + "/${file}"));
  sshPort = 2223;
  # the host-only guest service below
  probePort = 8000;
  # the stub model in the guests, for p0 (./hermes.nix)
  llmPort = 9999;
  llmRecord = "/var/lib/fake-llm/auth";
  # the guest's dashboard port for the host's nginx (./dashboard.nix)
  dashboardPort = 9119;
  dashboardHost = "infra-space.test";
  # clan-secret-prompt's guest port (./dashboard.nix)
  secretPromptPort = 9121;
  # the prompt page's (./dashboard.nix)
  promptPagePort = 9125;
  promptPageProbe = pkgs.writeShellScript "prompt-page-probe" ''
    PATH=${pkgs.coreutils}/bin
    shopt -s dotglob nullglob
    echo "root:" /*
    echo "elsewhere:" /etc/* /home/* /root/* /run/*
    echo "hermes:" ${lockedHome}/*
    cat /proc/net/dev
    head -c 15 ${lockedHome}/state.db
    echo
    : >> ${lockedHome}/state.db || echo "not writable"
  '';
  # a loopback OIDC issuer in memberA's guest (./test-oidc.py): a real
  # dashboard session for the secret page, without pocket-id
  oidcPort = 9898;
  lockedHome = inputs.hyperhermes.lib.lockedHermesHome "infra";
  briefState = "/var/lib/brief-test";
  briefRoot = pkgs.writeShellScript "brief-root-stub" ''
    [ "$1" = -n ] || exit 9
    case "$3" in
      send | send-nostamp)
        echo "$3" > ${briefState}/verb.txt
        cat > ${briefState}/sent.txt
        rc=$(cat ${briefState}/send-rc 2>/dev/null || echo 0)
        exit "$rc" ;;
      digest-json)
        cat ${briefState}/digest.json
        exit "$(cat ${briefState}/digest-rc 2>/dev/null || echo 0)" ;;
      recurring-json)
        cat ${briefState}/recurring.json 2>/dev/null || echo '{"tasks": []}'
        exit "$(cat ${briefState}/recurring-rc 2>/dev/null || echo 0)" ;;
    esac
    exit 8
  '';
  briefDispatch = pkgs.writeShellScript "fleet-brief-dispatch" ''
    export DISPATCH_SUDO=${briefRoot} DISPATCH_ROOT=stub
    exec ${pkgs.bash}/bin/bash ${../telegram-send/dispatch.sh}
  '';
  # the guest's veth addresses (./default.nix)
  guestV4 = "10.235.0.2";
  guestV6 = "fd23:5ace::2";
  memberNames = [
    "memberA"
    "memberB"
  ];

  # hyperconfig's devshell clan, its clan-cli a stub that must not run in
  # the guest (the wrapper must win)
  devshellClan = pkgs.callPackage ../../../tools/clan-system {
    clan-cli = pkgs.writeShellScriptBin "clan" ''
      echo "devshell clan-cli ran: $*"
      exit 3
    '';
  };

  # What clan provides to ./default.nix (./test-clan-stub.nix).
  clanStub = ./test-clan-stub.nix;

  secret = source: {
    inherit source;
    mode = "0400";
  };

  member =
    me:
    { nodes, ... }:
    {
      imports = [
        clanStub
        ./default.nix
        ../textfile-metrics.nix # patch-watch's exporter
        # an idmappable store for the guest's own user namespace
        daemonTest.hostModule
      ];
      # the container runs hermes' gateway and dashboard
      virtualisation.memorySize = if me == "memberA" then 4096 else 3072;
      # jobs are killed for memory below; the test driver's default panics
      boot.kernel.sysctl."vm.panic_on_oom" = lib.mkForce 0;
      virtualisation.cores = 2;
      # som's and amy's TPM, for infra's age identity
      virtualisation.tpm.enable = true;
      # the test build's builder, in the store the daemon serves (no
      # substituters in the sandbox)
      virtualisation.additionalPaths = [
        pkgs.pkgsStatic.busybox
        devshellClan
      ];
      # as on som and amy (../encrypted-dns.nix; clan's networkd)
      networking.nftables.enable = true;
      networking.useNetworkd = true;
      environment.systemPackages = [
        pkgs.netcat-openbsd
        pkgs.curl
        # for the guest (the store is shared): a query to this host's resolved
        pkgs.dnsutils
      ];
      # a user of the host, as som's agents and tenants
      users.users.tenant.isNormalUser = true;

      hyper.infraSpace = {
        enable = true;
        # som (memberA) runs the agent; amy (memberB) is the plain backup.
        hermes = me == "memberA";
        # som (memberA) builds every deploy itself; amy (memberB) does not.
        buildOnHost = me == "memberA";
        member = me;
        # the guest's test systems below (machines/ is the fleet's)
        gcRoots = {
          machines = [
            "testbox"
            "testpi"
          ];
          closureMachines = [ "testpi" ];
        };
        meshInterface = "eth1";
        members = lib.genAttrs memberNames (m: {
          address = nodes.${m}.networking.primaryIPv6Address;
          inherit sshPort;
          hostKey = pub "hostkey-${m}.pub";
        });
        sshPublicKey = pub "infra-space.pub";
        fleetCertAuthority = {
          publicKey = pub "ca.pub";
          hostNames = [ "managed" ];
        };
        # A later guest service for the host only (som's nginx in front of
        # a dashboard), carelessly opened in the guest's firewall.
        guestModules = lib.optional (me == "memberA") {
          # the morning brief's real ssh path, to managed as edi
          space.decisions.ediHost = "managed";
          # the stub model's failed runs must not start real repair runs
          infraSpace.jobDoctor.maxStartsPerDay = 0;
          # a size this VM has (the memory subtests below)
          services.hyperhermes.longJobs.memory = {
            max = lib.mkForce "600M";
            most = lib.mkForce "800M";
          };
          infraSpace.jobsMemory = "1300M";
          # the kernel check, with managed as its one host (by the fleet's key)
          infraSpace.patchWatch = {
            machines = [ "managed" ];
            suffix = "";
            laptops = [ ];
            spaces = { };
          };
        }
        ++ [
          (
            { pkgs, ... }:
            {
              systemd.services.host-only-probe = {
                wantedBy = [ "multi-user.target" ];
                serviceConfig.ExecStart = "${pkgs.socat}/bin/socat TCP6-LISTEN:${toString probePort},ipv6only=0,reuseaddr,fork EXEC:true";
              };
              networking.firewall.allowedTCPPorts = [ probePort ];
            }
          )
          # the real clan-cli needs the fleet's flake; the wrapper around it
          # is what is tested. The stub records its argv in ~/clan-argv
          # (one line each), its CLAN_AGE_STORE_DIR in ~/clan-store-dir and
          # whether the sync's lock was held in ~/clan-lock.
          # `clan slow-commit` writes and commits vars slowly, as `clan vars
          # generate` does, so the push unit fires mid-run, and holds the
          # wrapper's lock (~10 s) longer than the push unit's start
          # timeout, cut to 5 s here (5 min in production, where a `clan
          # machines update` outlasts that). `clan burst` commits 10 times
          # in ~5 s, as `clan vars fix` does (a commit per re-encrypted
          # file).
          (
            { pkgs, lib, ... }:
            {
              systemd.services.infra-space-secrets-push.serviceConfig.TimeoutStartSec = lib.mkForce "5s";
              infraSpace.clanPackage = pkgs.writeShellScriptBin "clan" ''
                set -eu
                printf '%s\n' "$@" > "$HOME/clan-argv"
                printf '%s\n' "''${CLAN_AGE_STORE_DIR-unset}" > "$HOME/clan-store-dir"
                # whether the sync's lock is held (by the wrapper) during the run
                lock=''${CLAN_AGE_STORE_DIR:-/nonexistent}/.git/clan-secrets-sync.lock
                if [ -e "$lock" ] && ! ${pkgs.util-linux}/bin/flock -n "$lock" true; then
                  echo locked > "$HOME/clan-lock"
                else
                  echo unlocked > "$HOME/clan-lock"
                fi
                export PATH=${pkgs.git}/bin:$PATH
                case "''${1:-}" in
                  slow-commit)
                    cd "$CLAN_AGE_STORE_DIR"
                    # a commit, then at once the next var's files, uncommitted
                    echo one > slow && git add slow && git commit --quiet -m slow1
                    echo two > slow
                    sleep 5
                    git commit --quiet -am slow2
                    echo three > slow
                    sleep 5
                    git commit --quiet -am slow3
                    ;;
                  burst)
                    cd "$CLAN_AGE_STORE_DIR"
                    for i in $(seq 10); do
                      echo "$i" > burst && git add burst && git commit --quiet -m "burst$i"
                      sleep 0.5
                    done
                    ;;
                  vars)
                    # as clan's age store: encrypted to infra's TPM
                    # identity, committed; generator `fail` echoes what
                    # it was given (the service must not pass that on)
                    cmd=$2
                    shift 2
                    if [ "''${1:-}" = --flake ]; then shift 2; fi
                    case "$cmd" in
                      set)
                        machine=$1 gen=''${2%/*} file=''${2#*/}
                        if [ "$gen" = fail ]; then
                          echo "error: refusing $(cat)" >&2
                          exit 1
                        fi
                        if [ "$gen" = hang ]; then
                          # clan stuck, with a child: the service's
                          # timeout must take the whole group
                          cat > /dev/null
                          sleep 601 &
                          sleep 601
                        fi
                        dir=$CLAN_AGE_STORE_DIR/clan-vars/per-machine/$machine/$gen/$file
                        mkdir -p "$dir"
                        export PATH=${pkgs.age}/bin:${pkgs.age-plugin-tpm}/bin:$PATH
                        age -r "$(age-plugin-tpm -y "$HOME/.config/age/identities")" -o "$dir/$file.age"
                        cd "$CLAN_AGE_STORE_DIR"
                        git add "$dir" && git commit --quiet -m "vars: update $gen/$file for machine $machine"
                        ;;
                      generate)
                        printf '%s\n' "$@" > "$HOME/clan-generated"
                        ;;
                    esac
                    ;;
                esac
              '';
            }
          )
        ]
        # No internet here: p0 is the stub model (the p0 credential still
        # goes along), and the check of the toolsets; where hermes runs.
        ++ lib.optional (me == "memberA") (
          { config, pkgs, ... }:
          {
            services.hyperhermes.settings.providers.p0.base_url = lib.mkForce "http://127.0.0.1:${toString llmPort}/v1";
            # The real model is Anthropic's (no internet here): the stub as p0.
            services.hyperhermes.initialModel = lib.mkForce {
              provider = "custom:p0";
              base_url = "http://127.0.0.1:${toString llmPort}/v1";
              default = "qwen";
            };
            systemd.services.fake-llm = {
              wantedBy = [ "multi-user.target" ];
              before = [ "hermes-agent-infra.service" ];
              serviceConfig = {
                StateDirectory = "fake-llm";
                ExecStart = "${pkgs.python3}/bin/python3 ${inputs.hyperhermes}/checks/locked-config/fake-llm.py ${toString llmPort} ${llmRecord}";
              };
            };
            environment.systemPackages = [
              (pkgs.writeShellScriptBin "infra-space-toolsets" ''
                exec ${config.services.hyperhermes.package.hermesVenv}/bin/python3 ${./test-toolsets.py}
              '')
              (pkgs.writeShellScriptBin "newest-prompt" ''
                exec ${pkgs.python3}/bin/python3 ${./prompt-page/newest-prompt.py} "$@"
              '')
              pkgs.curl
            ];
            # the prompt page's unit with another program: what it can reach
            systemd.services."prompt-page@".confinement.packages = [ promptPageProbe ];
            systemd.services."prompt-page@probe" = {
              overrideStrategy = "asDropin";
              serviceConfig = {
                Type = "oneshot";
                StandardInput = "null";
                ExecStart = [
                  ""
                  promptPageProbe
                ];
              };
            };
            # the dashboard's issuer (below): signs sessions for its group
            systemd.services.test-oidc = {
              wantedBy = [ "multi-user.target" ];
              before = [ "hermes-dashboard-infra.service" ];
              serviceConfig.ExecStart = "${config.services.hyperhermes.package.hermesVenv}/bin/python3 ${./test-oidc.py} ${toString oidcPort} ${config.infraSpace.hermes.dashboard.clientId} ${config.infraSpace.hermes.dashboard.allowedGroup}";
            };
            # clan-secret-prompt's clan timeout, short for the hang case
            systemd.services.clan-secret-prompt.environment.CLAN_SECRET_PROMPT_CLAN_TIMEOUT = "30";
          }
        );
      };
      # what ../provider-keys.nix and
      # ../pi-chat-openrouter.nix declare on som and amy
      clan.core.vars.generators.inference-api-key.files.token = { };
      clan.core.vars.generators.teamclaude-api-key.files.key = { };
      clan.core.vars.generators.openrouter-api-key.files.apikey = { };

      # A later deploy of som (memberA): a change of the guest alone,
      # switched in place, and one of the host's side of the container (an
      # nspawn flag), which restarts it.
      specialisation = lib.mkIf (me == "memberA") {
        guest-change.configuration.hyper.infraSpace.guestModules = [
          { environment.etc."infra-space-guest-change".text = "changed\n"; }
        ];
        host-change.configuration.containers.infra-space.extraFlags = [ "--setenv=INFRA_SPACE_TEST=1" ];
      };

      # memberA is som: the dashboard behind its nginx (plain HTTP here).
      hyper.infraSpace.dashboard = lib.mkIf (me == "memberA") {
        enable = true;
        host = dashboardHost;
        url = "http://${dashboardHost}";
        # ./test-oidc.py in the guest (hermes takes http on loopback)
        issuer = "http://127.0.0.1:${toString oidcPort}";
        clientSecretFile = "/etc/test-vars/oidc/secret";
      };
      # nginx's warnings (a request body spooled to a temp file) in the
      # journal: the secret page must never cause one
      services.nginx.logError = lib.mkIf (me == "memberA") "stderr info";
      # the control for that check: a location with nginx's default request
      # buffering (16k in memory, the rest spooled before the upstream is
      # tried; the dashboard's own `/` streams since chat uploads went to
      # 1 GiB), upstream deliberately closed
      services.nginx.virtualHosts.infra-space-dashboard.locations."= /_test_spool" = lib.mkIf (me == "memberA") {
        proxyPass = "http://127.0.0.1:9";
      };

      environment.etc = {
        "test-vars/infra-space-ssh/id_ed25519" = secret (keys + "/infra-space");
        "test-vars/infra-space-brief/id_ed25519" = secret (keys + "/brief");
        "test-vars/infra-space-github/id_ed25519" = secret (pkgs.writeText "github" "not a key\n");
        "test-vars/infra-space-secrets-github/id_ed25519" = secret (pkgs.writeText "secrets-github" "not a key\n");
        "test-vars/agave-geninf-ro/id_ed25519" = secret (pkgs.writeText "agave-geninf-ro" "not a key\n");
        "test-vars/infra-space-hostkey/ssh_host_ed25519_key" = secret (keys + "/hostkey-${me}");
        "test-vars/inference-api-key/token" = secret (pkgs.writeText "p0-token" "test-p0-token\n");
        "test-vars/teamclaude-api-key/key" = secret (pkgs.writeText "teamclaude-key" "sk-ant-oat01-test\n");
        "test-vars/openrouter-api-key/apikey" = secret (pkgs.writeText "openrouter-key" "sk-or-test-key\n");
        "test-vars/oidc/secret" = secret (pkgs.writeText "oidc" "test-client-secret\n");
      };
    };
in
pkgs.testers.runNixOSTest {
  name = "infra-space";
  globalTimeout = 1800;
  node.specialArgs = { inherit inputs; };

  nodes.memberA = member "memberA";
  nodes.memberB = member "memberB";

  nodes.managed = {
    imports = [ ./fleet-access.nix ];
    hyper.infraSpace.fleetAccess.keyFile = keys + "/infra-space.pub";
    services.openssh = {
      enable = true;
      hostKeys = [
        {
          type = "ed25519";
          path = "/etc/ssh/test_host_ed25519_key";
        }
      ];
      settings.HostCertificate = "${keys}/managed-host-cert.pub";
      # as on vit (machines/vit/configuration.nix)
      authorizedKeysFiles = lib.mkForce [ "/etc/ssh/authorized_keys.d/%u" ];
    };
    environment.etc."ssh/test_host_ed25519_key" = {
      source = keys + "/managed-host";
      mode = "0600";
    };
    environment.systemPackages = [ pkgs.netcat-openbsd ];

    # edi's fleet-brief (../telegram-send): the real forced command and
    # dispatcher; the root helper is a stub working in ${briefState}
    # (send/send-nostamp: the verb to verb.txt, stdin to sent.txt, exit
    # with send-rc if present;
    # digest-json: digest.json, exit with digest-rc if present;
    # recurring-json: recurring.json (no tasks if absent), recurring-rc).
    users.users.fleet-brief = {
      isSystemUser = true;
      group = "fleet-brief";
      useDefaultShell = true;
      openssh.authorizedKeys.keys = [ ''restrict,command="${briefDispatch}" ${pub "brief.pub"}'' ];
    };
    users.groups.fleet-brief = { };
    systemd.tmpfiles.rules = [ "d ${briefState} 0777 root root -" ];
  };

  testScript =
    { nodes, ... }:
    ''
      import json
      import re
      import shlex

      def guest(m, cmd, check=True):
          full = "nixos-container run infra-space -- runuser -u infra -- bash -lc " + shlex.quote(cmd)
          return m.succeed(full) if check else m.execute(full)

      def guest_root(m, cmd):
          return m.succeed("nixos-container run infra-space -- " + cmd)

      members = {"memberA": memberA, "memberB": memberB}

      ${daemonTest.pythonHelpers}

      def reach_each_other():
          for me, m in members.items():
              for other in members:
                  if other == me:
                      continue
                  out = guest(m, f"ssh -o BatchMode=yes infra-space-{other} 'id -un'")
                  assert out.strip() == "infra", out

      start_all()
      managed.wait_for_unit("sshd.service")
      for m in members.values():
          m.wait_for_unit("container@infra-space.service")
          m.wait_until_succeeds("nixos-container run infra-space -- systemctl is-active sshd.service infra-space-secrets.service", timeout=120)
          for unit in ["infra-space-clone", "infra-space-clone-secrets"]:
              m.wait_until_succeeds(f"nixos-container run infra-space -- systemctl show -p ActiveState --value {unit}.service | grep -qx inactive", timeout=120)

      with subtest("credentials: 0400 infra on the guest's own /run"):
          for m in members.values():
              for name in ["ssh", "github", "secrets-github", "agave-geninf-ro"]:
                  out = guest_root(m, f"stat -c '%a %U %G' /run/infra-space/secrets/{name}").strip()
                  assert out == "400 infra infra", (name, out)
              out = guest_root(m, "findmnt -n -o TARGET,FSTYPE -T /run/infra-space/secrets/ssh").split()
              assert out == ["/run", "tmpfs"], out
              # the guest's own tmpfs, not a host path bound in
              src = guest_root(m, "findmnt -n -o SOURCE -T /run/infra-space/secrets/ssh").strip()
              assert "[" not in src, src
              # the ssh host key is sshd's alone
              guest_root(m, "test ! -e /run/infra-space/secrets/ssh-host-key")
              out = guest_root(m, "stat -c '%a %U' /run/infra-space/ssh_host_ed25519_key").strip()
              assert out == "600 root", out
              # only the `clan` wrapper sets the store (a raw clan-cli fails
              # instead of using it unsynced); hyperconfig's clan finds the
              # wrapper at /etc/infra-space/clan
              assert guest(m, "echo \"''${CLAN_AGE_STORE_DIR-unset}\"").strip() == "unset"
              guest(m, "test -x /etc/infra-space/clan && test \"$(readlink -f /etc/infra-space/clan)\" = \"$(readlink -f /run/current-system/sw/bin/clan)\"")
              guest_root(m, "sh -c '! systemctl show -p Environment infra-space-secrets-push.service | grep -q CLAN_AGE_STORE_DIR'")

      with subtest("the members reach each other's container"):
          reach_each_other()

      with subtest("networkd keeps off the container's veth, also across its restart"):
          for m in members.values():
              m.succeed("networkctl status ve-infra-space | grep -E 'State: .*unmanaged'")
              # only the containers module's addresses (and the kernel's
              # v6 link-local): no networkd /28 or 169.254 the forward
              # could take as its source
              addrs = sorted(a for a in m.succeed("ip -o addr show dev ve-infra-space | awk '{print $4}'").split() if not a.startswith("fe80:"))
              assert addrs == ["10.235.0.1/32", "fd23:5ace::1/128"], addrs
              m.succeed("systemctl restart systemd-networkd.service")
              m.wait_for_unit("systemd-networkd.service")
              m.succeed("ip route get ${guestV4} | grep -q 'dev ve-infra-space src 10.235.0.1'")
              m.succeed("ip -6 route get ${guestV6} | grep 'dev ve-infra-space' | grep -q 'src fd23:5ace::1'")
          reach_each_other()

      with subtest("each container is root on the managed machine"):
          for m in members.values():
              out = guest(m, "ssh -o BatchMode=yes root@managed 'id -un'")
              assert out.strip() == "root", out

      with subtest("the guest sshd answers on the mesh address only"):
          for name in members:
              node = members[name]
              v6 = {"memberA": "${nodes.memberA.networking.primaryIPv6Address}", "memberB": "${nodes.memberB.networking.primaryIPv6Address}"}[name]
              v4 = {"memberA": "${nodes.memberA.networking.primaryIPAddress}", "memberB": "${nodes.memberB.networking.primaryIPAddress}"}[name]
              managed.succeed(f"nc -z -w 5 {v6} ${toString sshPort}")
              managed.fail(f"nc -z -w 5 {v4} ${toString sshPort}")

      with subtest("the guest admits its host only, not a LAN peer routing to it"):
          for name, node in members.items():
              node.wait_until_succeeds("nc -z -w 5 ${guestV4} ${toString probePort}", timeout=60)
              node.succeed("nc -z -w 5 ${guestV6} ${toString probePort}")
              v6 = {"memberA": "${nodes.memberA.networking.primaryIPv6Address}", "memberB": "${nodes.memberB.networking.primaryIPv6Address}"}[name]
              v4 = {"memberA": "${nodes.memberA.networking.primaryIPAddress}", "memberB": "${nodes.memberB.networking.primaryIPAddress}"}[name]
              # managed stands in for a peer on amy's wifi or som's LAN
              managed.succeed(f"ip route add ${guestV4}/32 via {v4}")
              managed.succeed(f"ip -6 route add ${guestV6}/128 via {v6}")
              for port in [22, ${toString probePort}]:
                  managed.fail(f"nc -z -w 5 ${guestV4} {port}")
                  managed.fail(f"nc -z -w 5 ${guestV6} {port}")
              managed.succeed("ip route del ${guestV4}/32", "ip -6 route del ${guestV6}/128")

      with subtest("the guest is an untrusted client of the host's nix-daemon, root included"):
          for m in members.values():
              check_untrusted(m, "infra-space", "infra", "${pkgs.pkgsStatic.busybox}")
          # hermes' locked pins: immutable through the host's helper, as
          # the guest's root (in its own user namespace) cannot set it
          m = memberA
          guest_root(m, "systemctl is-active hermes-locked-infra.service")
          out = m.succeed("${pkgs.e2fsprogs}/bin/lsattr -d /var/lib/nixos-containers/infra-space${lockedHome}/config.yaml")
          assert out.split()[0].count("i") == 1, out
          rc, out = m.execute("nixos-container run infra-space -- ${pkgs.e2fsprogs}/bin/chattr -i ${lockedHome}/config.yaml 2>&1")
          assert rc != 0, out
          # the helper takes the guest's root only, and its own files only
          rc, out = m.execute("nixos-container run infra-space -- runuser -u infra -- ${pkgs.python3}/bin/python3 -c "
              + shlex.quote("import socket, os; s = socket.socket(socket.AF_UNIX); s.connect('/run/space-immutable/socket')"))
          assert rc != 0, out
          m.succeed("journalctl -u 'space-immutable-infra-space@*' | grep -q 'ok'")
          # and only for entries of the locked home: a root file elsewhere
          # in its tree is refused
          guest_root(m, "touch /root/not-pinned")
          rc, out = m.execute("nixos-container run infra-space -- ${pkgs.python3}/bin/python3 -c " + shlex.quote(
              "import os, socket; s = socket.socket(socket.AF_UNIX); s.connect('/run/space-immutable/socket'); "
              "fd = os.open('/root/not-pinned', os.O_RDONLY); socket.send_fds(s, [b'1'], [fd]); print(s.recv(512).decode())"))
          assert rc == 0 and "error: not an entry of ${lockedHome}" in out, out
          out = m.succeed("${pkgs.e2fsprogs}/bin/lsattr /var/lib/nixos-containers/infra-space/root/not-pinned")
          assert "i" not in out.split()[0], out

      with subtest("nix build works as infra"):
          busybox = "${pkgs.pkgsStatic.busybox}"
          expr = (
              'derivation { name = "infra-space-test"; system = builtins.currentSystem; '
              f'builder = "''${{builtins.storePath "{busybox}"}}/bin/sh"; '
              'args = [ "-c" "echo built > $out" ]; }'
          )
          for m in members.values():
              out = guest(m, f"nix build --impure --no-link --print-out-paths --expr {shlex.quote(expr)}").strip()
              assert guest(m, f"cat {out}").strip() == "built", out

      with subtest("without GitHub the clones give up softly"):
          for m in members.values():
              for unit, checkout in [("infra-space-clone", "hyperconfig"), ("infra-space-clone-secrets", "clan-secrets")]:
                  guest_root(m, f"test ! -e /home/infra/{checkout}")
                  guest_root(m, f"journalctl -u {unit}.service | grep -q 'trying again in 15 min'")
                  guest_root(m, f"systemctl is-active {unit}.timer")

      with subtest("infra's age identity on the host's TPM, out of tenant's reach"):
          identities = "/var/lib/infra-space/home/.config/age/identities"
          host_age = "PATH=${pkgs.age}/bin:${pkgs.age-plugin-tpm}/bin:$PATH"
          for m in members.values():
              guest(m, "mkdir -p ~/.config/age && age-plugin-tpm --generate -o ~/.config/age/identities")
              recipient = guest(m, "age-plugin-tpm -y ~/.config/age/identities").strip()
              out = guest(m, f"set -o pipefail; echo tpm-secret | age -r {recipient} | age -d -i ~/.config/age/identities").strip()
              assert out == "tpm-secret", out
              m.succeed(f"echo tpm-secret | {host_age} age -r {recipient} -o /tmp/secret.age", "chmod 0644 /tmp/secret.age")
              m.fail(f"runuser -u tenant -- cat {identities}")
              m.fail(f"runuser -u tenant -- env {host_age} age -d -i {identities} /tmp/secret.age")
              # a copy is no use without the TPM, which only root and the
              # guest's infra may open
              m.succeed(f"install -m 0644 {identities} /tmp/identities")
              m.fail(f"runuser -u tenant -- env {host_age} age -d -i /tmp/identities /tmp/secret.age")
              assert m.succeed(f"{host_age} age -d -i /tmp/identities /tmp/secret.age").strip() == "tpm-secret"
              m.succeed("rm /tmp/identities /tmp/secret.age")

      with subtest("the clan wrapper keeps the secrets store in sync, failing loudly"):
          m = memberB
          store = "/home/infra/clan-secrets"
          remote = "/home/infra/secrets-remote.git"
          upstream = "/home/infra/upstream"

          def tip(repo):
              return guest(m, f"git -C {repo} rev-parse main").strip()

          # a write (the stub ignores the arguments): reads skip the sync
          def clan_fails():
              rc, out = guest(m, "clan vars generate 2>&1", check=False)
              assert rc != 0, out
              return out

          # the timer and the path unit stay out of the wrapper's part
          guest_root(m, "systemctl stop infra-space-secrets-push.path infra-space-secrets-push.timer")
          # GitHub's repo, a second writer's clone of it, and the checkout
          # as infra-space-clone-secrets makes it
          guest(m, f"git init --quiet --bare --initial-branch=main {remote}")
          guest(m, f"git clone --quiet {remote} {upstream} 2>/dev/null; cd {upstream} && echo first > var && git add var && git commit --quiet -m first && git push --quiet origin main")
          guest(m, f"git clone --quiet --branch main {remote} {store} && cd {store} && jj git init --colocate")

          # clan's commit goes up with the run
          guest(m, f"cd {store} && echo local1 > var && git commit --quiet -am local1")
          guest(m, "clan vars generate")
          assert tip(remote) == tip(store)
          # the wrapper hands the real clan its store
          assert guest(m, "cat ~/clan-store-dir").strip() == store
          assert guest(m, "cat ~/clan-lock").strip() == "locked"

          # hyperconfig's devshell clan first on PATH (direnv's `use flake`):
          # the wrapper runs, not its clan-cli. A read: the store, no lock.
          devshell = "export PATH=${devshellClan}/bin:$PATH;"
          assert guest(m, f"{devshell} command -v clan").strip() == "${devshellClan}/bin/clan"
          guest(m, f"rm -f ~/clan-argv && {devshell} clan vars get testbox api/token")
          assert guest(m, "cat ~/clan-argv").split() == ["vars", "get", "testbox", "api/token"]
          assert guest(m, "cat ~/clan-store-dir").strip() == store
          assert guest(m, "cat ~/clan-lock").strip() == "unlocked"
          # a write: under the sync's lock, pulled before and pushed after
          guest(m, f"cd {upstream} && git pull --quiet --ff-only origin main && echo up0 > other && git add other && git commit --quiet -m up0 && git push --quiet origin main")
          guest(m, f"cd {store} && echo local0 > var && git commit --quiet -am local0")
          guest(m, f"{devshell} clan vars generate")
          assert guest(m, "cat ~/clan-lock").strip() == "locked"
          assert guest(m, f"cat {store}/other").strip() == "up0"
          assert tip(remote) == tip(store)
          # and it waits for a sync holding the lock: nothing runs until
          # the holder lets go
          lock = f"{store}/.git/clan-secrets-sync.lock"
          guest(m, "rm -f ~/release ~/clan-argv ~/devshell-rc")
          guest_root(m, f"systemd-run --uid=infra --gid=infra --unit=devshell-lockholder ${pkgs.util-linux}/bin/flock {lock} ${pkgs.bash}/bin/bash -c 'until [ -e /home/infra/release ]; do sleep 0.1; done'")
          guest(m, f"timeout 10 bash -c 'while flock -n {lock} true; do sleep 0.1; done'")
          guest_root(m, "systemd-run --uid=infra --gid=infra --unit=devshell-write -p WorkingDirectory=/home/infra -E HOME=/home/infra -E PATH=${devshellClan}/bin:/run/current-system/sw/bin ${pkgs.bash}/bin/bash -c 'clan vars generate; echo $? > /home/infra/devshell-rc'")
          guest_root(m, "sleep 2")
          guest(m, "test ! -e ~/clan-argv")
          guest_root(m, "systemctl is-active devshell-write.service")
          guest(m, "touch ~/release")
          m.wait_until_succeeds("nixos-container run infra-space -- test -e /home/infra/devshell-rc", timeout=30)
          assert guest(m, "cat ~/devshell-rc").strip() == "0"
          assert guest(m, "cat ~/clan-argv").split() == ["vars", "generate"]
          assert tip(remote) == tip(store)
          # outside infra-space (the host: no wrapper) it is plain clan-cli
          rc, out = m.execute("${devshellClan}/bin/clan vars get x y 2>&1")
          assert rc == 3 and "devshell clan-cli ran: vars get x y" in out, (rc, out)

          # the same var written upstream and here
          guest(m, f"cd {upstream} && git pull --quiet --ff-only origin main && echo upstream > var && git commit --quiet -am upstream && git push --quiet origin main")
          guest(m, f"cd {store} && echo local2 > var && git commit --quiet -am local2")
          local = tip(store)
          out = clan_fails()
          assert "  var\n" in out and "Secrets store conflict" in out, out
          guest(m, f"cd {store} && test ! -e .git/rebase-merge && test ! -e .git/rebase-apply && test -z \"$(git status --porcelain)\"")
          assert tip(store) == local
          assert guest(m, f"cat {store}/var").strip() == "local2"
          # the runbook: keep upstream's version, `--ours` in a rebase
          guest(m, f"cd {store} && ! git rebase origin/main && git checkout --ours -- var && git add var && GIT_EDITOR=true git rebase --continue")
          assert guest(m, f"cat {store}/var").strip() == "upstream"
          guest(m, "clan vars generate")
          assert tip(remote) == tip(store)

          # a failed push unit blocks the wrapper until it succeeds again
          guest(m, f"git -C {store} remote set-url origin /nonexistent")
          m.fail("nixos-container run infra-space -- systemctl start infra-space-secrets-push.service")
          guest_root(m, "systemctl is-failed infra-space-secrets-push.service")
          guest(m, f"git -C {store} remote set-url origin {remote}")
          out = clan_fails()
          assert "infra-space-secrets-push.service failed" in out and "journalctl -u infra-space-secrets-push.service" in out, out
          assert "If it lists conflicting files" in out and "Secrets store conflict" in out, out
          guest(m, "systemctl start infra-space-secrets-push.service")
          guest(m, "clan vars generate")

          # a commit made without the wrapper goes up through the path unit
          guest_root(m, "systemctl start infra-space-secrets-push.path infra-space-secrets-push.timer")
          guest(m, f"cd {store} && echo local3 > var && git commit --quiet -am local3")
          m.wait_until_succeeds("nixos-container run infra-space -- runuser -u infra -- bash -lc "
                                + shlex.quote(f"test $(git -C {remote} rev-parse main) = $(git -C {store} rev-parse main)"), timeout=60)

          # the path unit fires on clan's commits mid-run, and leaves the
          # store to the run (whose push takes those commits up) instead of
          # pulling under it or waiting for it past its start timeout
          # (a second's gap: --since has seconds, the deliberate failure
          # above must fall before it)
          guest_root(m, "sleep 1.1")
          since = guest_root(m, "date +%s").strip()
          guest(m, "clan slow-commit")
          assert tip(remote) == tip(store)
          m.wait_until_succeeds("nixos-container run infra-space -- sh -c "
                                + shlex.quote("case $(systemctl show -p ActiveState --value infra-space-secrets-push.service) in inactive|failed) ;; *) exit 1;; esac"), timeout=60)
          guest_root(m, "sh -c '! systemctl is-failed --quiet infra-space-secrets-push.service'")
          out = guest_root(m, f"journalctl -o cat -u infra-space-secrets-push.service --since @{since}")
          assert "Starting" in out and "Failed" not in out and "timeout" not in out.lower(), out

          # a burst of clan's commits (more than systemd's default 5 starts
          # in 10 s) leaves neither the push unit nor the path unit failed,
          # and the path unit watching
          since = guest_root(m, "date +%s").strip()
          guest(m, "clan burst")
          assert tip(remote) == tip(store)
          m.wait_until_succeeds("nixos-container run infra-space -- sh -c "
                                + shlex.quote("case $(systemctl show -p ActiveState --value infra-space-secrets-push.service) in inactive|failed) ;; *) exit 1;; esac"), timeout=60)
          units = "infra-space-secrets-push.service infra-space-secrets-push.path"
          rc, out = m.execute(f"nixos-container run infra-space -- systemctl status --no-pager {units} 2>&1")
          print(out)
          guest_root(m, f"sh -c '! systemctl is-failed --quiet {units}'")
          guest_root(m, "systemctl is-active infra-space-secrets-push.path")
          out = guest_root(m, f"journalctl -o cat -u infra-space-secrets-push.service --since @{since}")
          assert out.count("a clan run holds the secrets store") > 5, out
          # still watching: a commit afterwards goes up on its own
          guest(m, f"cd {store} && echo local4 > var && git commit --quiet -am local4")
          m.wait_until_succeeds("nixos-container run infra-space -- runuser -u infra -- bash -lc "
                                + shlex.quote(f"test $(git -C {remote} rev-parse main) = $(git -C {store} rev-parse main)"), timeout=60)

      with subtest("som's clan builds every deploy on its host; amy's leaves clan's default"):
          # memberA's store, as infra-space-clone-secrets makes it from a
          # repo without commits (memberB's is the one above)
          remote = "/home/infra/secrets-remote.git"
          store = "/home/infra/clan-secrets"
          guest(memberA, f"git init --quiet --bare --initial-branch=main {remote} && git clone --quiet {remote} {store} 2>/dev/null && git -C {store} symbolic-ref HEAD refs/heads/main")

          # what the real clan-cli gets from the wrapper
          def argv(m, args):
              guest(m, f"rm -f ~/clan-argv && clan {args}")
              return guest(m, "cat ~/clan-argv").splitlines()

          on_host = ["--build-host", "localhost"]
          assert argv(memberA, "machines update foo") == ["machines", "update", *on_host, "foo"]
          assert argv(memberA, "m u foo bar") == ["m", "u", *on_host, "foo", "bar"]
          assert argv(memberA, "machines update -- foo") == ["machines", "update", *on_host, "--", "foo"]
          # a build host the caller names stays the only one
          assert argv(memberA, "machines update --build-host x foo") == ["machines", "update", "--build-host", "x", "foo"]
          assert argv(memberA, "machines update foo --build-host=x") == ["machines", "update", "foo", "--build-host=x"]
          # other subcommands as they are
          assert argv(memberA, "vars list foo") == ["vars", "list", "foo"]
          assert argv(memberA, "machines build foo") == ["machines", "build", "foo"]
          # amy (option off): nothing added
          assert argv(memberB, "machines update foo") == ["machines", "update", "foo"]

      with subtest("afk as infra: runs, finds its keys, no web tools"):
          import json

          # From $HOME, as after an ssh login: omp reads project settings
          # from the cwd, and runuser keeps root's.
          def afk_setting(m, key):
              out = guest(m, f"cd ~ && afk config get {key} --json")
              return json.loads(out[out.index("{"):])["value"]

          pinned = ["web_search.enabled", "fetch.enabled", "browser.enabled"]
          for m in members.values():
              guest(m, "cd ~ && afk --version")
              # models.yml routes anthropic through TeamClaude, keys by command
              models = guest(m, "cat ~/.omp/profiles/afk/agent/models.yml")
              assert '"!teamclaude-api-key"' in models and '"!p0-api-key"' in models, models
              assert '"!openrouter-api-key"' in models, models
              assert guest(m, "openrouter-api-key").strip() == "sk-or-test-key"
              assert guest(m, "p0-api-key").strip() == "test-p0-token"
              assert guest(m, "teamclaude-api-key").strip() == "sk-ant-oat01-test"
              for key in pinned:
                  assert afk_setting(m, key) is False, key
              # an unpinned distro default still comes through
              assert afk_setting(m, "startup.quiet") is True
              # the user's (or the agent's) config.yml cannot switch them back on
              guest(m, "printf 'web_search:\\n  enabled: true\\nfetch:\\n  enabled: true\\nbrowser:\\n  enabled: true\\n' > ~/.omp/profiles/afk/agent/config.yml")
              for key in pinned:
                  assert afk_setting(m, key) is False, key
              guest(m, "rm ~/.omp/profiles/afk/agent/config.yml")
              # no personal skills: nothing links ~/.agents/skills
              guest(m, "test ! -e ~/.agents/skills")
              guest(m, "tmux -V")
      allowlist = ["code_execution", "delegation", "file", "memory", "session_search", "skills", "terminal", "todo", "vision"]
      # what these toolsets hold; session_search and todo_list sit behind
      # hermes' tool search
      deferred = {"session_search", "todo_list"}
      direct = {"delegate_task", "execute_code", "memory", "patch", "process_manage", "read_file", "search_files",
                "skill_manage", "skill_view", "skills_list", "terminal", "vision_analyze", "write_file"}
      bridge = {"tool_call", "tool_describe", "tool_search"}
      # the desktop app's own sessions only
      desktop_tools = {"annotate_preview", "close_terminal", "desktop_preview", "drive_preview", "focus_pane",
                       "gui_tour", "read_terminal", "read_window_below", "set_theme", "show_tip"}

      with subtest("hermes runs as infra on memberA, its configuration out of infra's reach; none on memberB"):
          memberB.fail("nixos-container run infra-space -- systemctl cat hermes-agent-infra.service")
          m = memberA
          m.wait_until_succeeds(
              "nixos-container run infra-space -- systemctl is-active hermes-locked-infra.service "
              "hermes-agent-infra.service hermes-dashboard-infra.service", timeout=300)
          pid = guest_root(m, "systemctl show -p MainPID --value hermes-agent-infra.service").strip()
          assert guest_root(m, f"stat -c %U /proc/{pid}").strip() == "infra", pid
          # hardened (core's hardening.nix), in the container too
          status = guest_root(m, f"cat /proc/{pid}/status")
          assert "NoNewPrivs:\t1" in status and "Seccomp:\t2" in status, status
          # the keys, from the host's credentials into root's .env
          env = guest_root(m, "cat ${lockedHome}/.env")
          assert "P0_API_KEY=test-p0-token" in env, env
          assert "ANTHROPIC_TOKEN=sk-ant-oat01-test" in env, env
          assert "ANTHROPIC_BASE_URL=https://teamclaude.davhau.com" in env, env
          assert "HERMES_DASHBOARD_OIDC_CLIENT_SECRET=test-client-secret" in env, env
          for name in [".env", "config.yaml"]:
              guest(m, f"test ! -w ${lockedHome}/{name}")
              guest(m, f"! (echo X=1 >> ${lockedHome}/{name}) 2>/dev/null")
              guest(m, f"! rm -f ${lockedHome}/{name} 2>/dev/null")
          guest(m, "test ! -w ${lockedHome}/plugins")
          guest(m, "! touch ${lockedHome}/plugins/planted 2>/dev/null")
          guest(m, "! mv ${lockedHome}/plugins ${lockedHome}/plugins.old 2>/dev/null")
          guest_root(m, "test -d ${lockedHome}/plugins -a ! -e ${lockedHome}/plugins/planted")

      with subtest("hermes' own resolution gives exactly the allowlist, on every platform"):
          import json
          check = (
              "pid=$(systemctl show -p MainPID --value hermes-agent-infra.service); "
              "mapfile -d ''' < /proc/$pid/environ envs; "
              'exec runuser -u infra -- env -i "''${envs[@]}" /run/current-system/sw/bin/infra-space-toolsets'
          )
          got = json.loads(guest_root(memberA, "bash -c " + shlex.quote(check)).strip().splitlines()[-1])
          print(json.dumps(got))
          for platform, toolsets in got["platforms"].items():
              assert toolsets == allowlist, (platform, toolsets)
          assert set(got["tools"]) == direct | bridge, got["tools"]
          assert set(got["session_tools"]["tui"]) == direct | deferred, got["session_tools"]
          assert set(got["session_tools"]["gui"]) == direct | deferred | desktop_tools, got["session_tools"]
          assert got["memory"]["nudge_interval"] == 0 and got["memory"]["background_consolidation"] == "stage", got["memory"]
          assert got["checkpoints"] is False, got
          # core's `maps` (web fetching) next to the module's list
          assert {"maps", "apple-notes", "xurl"} <= set(got["skills_disabled"]), got["skills_disabled"]
          assert "systematic-debugging" not in got["skills_disabled"], got["skills_disabled"]
          # of the package's bundled skills and ours (Nix's), the allowlist
          # stays enabled, and hermes' essential ones (hermes-agent), which
          # must stay off the raw list too: skill_view checks that one
          skills = json.loads('${builtins.toJSON nodes.memberA.containers.infra-space.config.infraSpace.hermes.skills}')
          allowed = set(skills["allowed"])
          essential = set(skills["essential"])
          assert set(got["skills_essential"]) == essential, got["skills_essential"]
          assert not (essential & set(got["skills_disabled_raw"])), got["skills_disabled_raw"]
          # ours, the Nix skill roots (./hermes.nix nixSkills), are exactly
          # what hermes finds in its external dirs
          ours = set(skills["nix"])
          assert set(got["skills_external"]) == ours, got["skills_external"]
          assert "nixpkgs-bump" in ours, sorted(ours)
          enabled = (set(skills["bundled"]) | ours) - set(got["skills_disabled"])
          assert enabled == allowed | essential, sorted(enabled)
          # hermes' own catalog, so skills the package ships beyond its
          # source's show up too
          rest = set(got["skills_all"]) - set(got["skills_disabled"]) - ours
          assert rest <= allowed | essential, sorted(rest)
          # skills_list offers the allowlist, none of the others, and
          # skill_view serves every one it offers
          assert allowed | essential <= set(got["skills_listed"]), got["skills_listed"]
          assert not (set(got["skills_listed"]) & (set(skills["bundled"]) - allowed - essential)), got["skills_listed"]
          assert got["skills_viewable"] == got["skills_listed"], (got["skills_listed"], got["skills_viewable"])

      with subtest("hermes answers through p0's credential"):
          out = guest(memberA, "hermes chat -Q -q ping")
          assert "locked-pong" in out, out
          assert "Bearer test-p0-token" in guest_root(memberA, "cat ${llmRecord}")

      def call(tool, **args):
          """One turn in which the stub model calls the tool; what hermes gave it back."""
          return "hermes chat -Q -q " + shlex.quote(f"CALL {tool} " + json.dumps(args))

      with subtest("memory and execute_code work in the hardened gateway"):
          out = guest(memberA, call("memory", action="add", target="memory", content="the vault is called zebra"))
          assert "locked-pong" in out and '"success": true' in out, out
          assert "zebra" in guest(memberA, "cat ${lockedHome}/memories/MEMORY.md")
          cell = (
              "import sys\n"
              "from hermes_tools import terminal, write_file\n"
              "print('CELL', sys.version_info.major, terminal('id -un; grep Seccomp: /proc/self/status')['output'])\n"
              "write_file('/home/infra/from-cell', 'written')\n"
              "print('CGROUP', open('/proc/self/cgroup').read())\n"
          )
          out = guest(memberA, call("execute_code", code=cell))
          assert "CELL 3 infra" in out and "hermes-fg-" in out, out
          # the user manager's filter (core's hardening.nix) holds in the cell
          assert re.search(r"Seccomp:(\\t|\s)+2", out), out
          assert "written" in guest(memberA, "cat /home/infra/from-cell")

      with subtest("vision_analyze loads an image file, and nothing from the guest's own network"):
          guest(memberA, "echo iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAAb0lEQVR4nO3PAQkAAAyEwO9feoshgnABdLep8QUNyPEFDcjxBQ3I8QUNyPEFDcjxBQ3I8QUNyPEFDcjxBQ3I8QUNyPEFDcjxBQ3I8QUNyPEFDcjxBQ3I8QUNyPEFDcjxBQ3I8QUNyPEFDcjxBQ3IPanc8OLDQitxAAAAAElFTkSuQmCC | base64 -d > /home/infra/red.png")
          out = guest(memberA, call("vision_analyze", image_url="/home/infra/red.png", question="what is it"))
          assert "Image loaded into your context" in out, out
          for url in ["http://127.0.0.1:${toString llmPort}/v1/models", "http://10.235.0.1/x.png"]:
              out = guest(memberA, call("vision_analyze", image_url=url, question="what is it"))
              assert "unsafe or private URL" in out, out

      with subtest("a restart during an execute_code cell: it ends, its command is named with its output, nothing runs twice"):
          cell = (
              "from hermes_tools import terminal\n"
              "print('cell', file=open('/home/infra/cell-runs', 'a'))\n"
              "terminal('echo command >> /home/infra/cell-runs; sleep 45; echo end >> /home/infra/cell-runs; echo COMMAND-OUTPUT; exit 7')\n"
              "print('after', file=open('/home/infra/cell-runs', 'a'))\n"
          )
          guest(memberA, "printf %s " + shlex.quote(call("execute_code", code=cell)) + " > /home/infra/cell-restart")
          guest(memberA, "XDG_RUNTIME_DIR=/run/user/$(id -u) systemd-run --user --unit=cell-restart --collect "
                "-p StandardOutput=file:/home/infra/cell-out -p StandardError=file:/home/infra/cell-err "
                "/run/current-system/sw/bin/bash -l /home/infra/cell-restart")
          try:
              memberA.wait_until_succeeds(
                  "nixos-container run infra-space -- grep -qs command /home/infra/cell-runs", timeout=90)
          except Exception:
              print(guest(memberA, "tail -n 50 /home/infra/cell-restart /home/infra/cell-out /home/infra/cell-err"))
              print(guest_root(memberA, "journalctl -n 60 --no-pager"))
              raise
          guest_root(memberA, "systemctl restart hermes-agent-infra.service")
          memberA.wait_until_succeeds(
              "nixos-container run infra-space -- grep -q locked-pong /home/infra/cell-out", timeout=300)
          out = guest(memberA, "cat /home/infra/cell-out")
          assert "its effect is UNKNOWN" in out, out
          # ... and names the command the cell was waiting for
          # (hyperhermes' hermes-cell-command-handover.patch)
          named = re.search(r"runs on, or has finished since, as background process (proc_[0-9a-f]{12})", out)
          assert named is not None, out
          # the command the cell had started is in a scope of its own and
          # runs on; the cell's next line never comes
          memberA.wait_until_succeeds(
              "nixos-container run infra-space -- grep -q end /home/infra/cell-runs", timeout=90)
          memberA.sleep(5)
          runs = guest(memberA, "cat /home/infra/cell-runs").split()
          assert runs == ["cell", "command", "end"], runs
          # its output and exit status are there under that id
          # (the same chat: another one may not read its processes)
          chat = re.search(r"^session_id: (\S+)$", out, re.M) or re.search(
              r"^session_id: (\S+)$", guest(memberA, "cat /home/infra/cell-err"), re.M)
          assert chat is not None, out
          out = guest(memberA, call("process_manage", action="wait", session_id=named.group(1), timeout=60)
                      + f" --resume {chat.group(1)}")
          assert "COMMAND-OUTPUT" in out and re.search(r'"exit_code": 7\b', out), out

      def job_log(name):
          return f"/home/infra/.local/state/agent-run/{name}.log"

      def job_says(name, pattern):
          memberA.wait_until_succeeds(
              f"nixos-container run infra-space -- grep -qE '{pattern}|^agent-run: ended' {job_log(name)}", timeout=120)
          out = guest(memberA, f"cat {job_log(name)}")
          assert re.search(pattern, out, re.M), out
          return out

      def hosts():
          return guest_root(memberA, "systemctl show -p MainPID --value hermes-agent-infra.service hermes-dashboard-infra.service")

      def hold(name, mib):
          """A job that fills that many MiB and keeps them."""
          code = f"import time; x = b'x' * ({mib} << 20); print('held', flush=True); time.sleep(900)"
          # (runuser keeps root's directory, which infra can't enter)
          guest(memberA, f"cd ~ && agent-run --name {name} -- ${pkgs.python3}/bin/python3 -c " + shlex.quote(code))

      def running(name):
          return guest(memberA, f"XDG_RUNTIME_DIR=/run/user/$(id -u) systemctl --user is-active {name}", check=False)[0] == 0

      with subtest("a job that takes too much memory ends alone and says so"):
          before = hosts()
          hold("mem-small", 100)
          job_says("mem-small", "^held")
          hold("mem-big", 900)
          out = job_says("mem-big", "^(held|agent-run: ended)")
          assert "ended, oom-kill: out of memory: the job reached its own limit of 0.6G" in out, out
          out = guest(memberA, "agent-run --list")
          assert re.search(r"^mem-big  ended, oom-kill: out of memory", out, re.M), out
          assert running("mem-small") and hosts() == before
          # the scopes of hermes' own commands have the limit too, and
          # execute_code's python the OOM score of a terminal command
          cell = (
              "own = open('/proc/self/cgroup').read().strip()[3:]\n"
              "print('LIMIT', open('/sys/fs/cgroup' + own + '/memory.max').read(), 'SCORE', open('/proc/self/oom_score_adj').read())\n"
              "from hermes_tools import terminal\n"
              "print('COMMAND', terminal('c=$(cut -d: -f3 /proc/self/cgroup); echo $c; cat /sys/fs/cgroup$c/memory.max')['output'])\n"
          )
          out = guest(memberA, call("execute_code", code=cell))
          assert re.search(r"LIMIT 629145600\D+SCORE 300\b", out), out
          assert re.search(r"COMMAND \S*/hermes-(worker|fg)-\S+?\.scope\D+629145600\b", out), out

      with subtest("when all jobs together take too much, a deploy, the gateway and the dashboard go on"):
          slice_ = "user-${toString nodes.memberA.containers.infra-space.config.space.uid}.slice"
          assert guest_root(memberA, f"systemctl show -p MemoryMax --value {slice_}").strip() == str(1300 << 20)
          hold("mem-ship", 450)
          job_says("mem-ship", "^held")
          hold("mem-one", 400)
          job_says("mem-one", "^held")
          hold("mem-two", 500)
          memberA.wait_until_succeeds(
              f"nixos-container run infra-space -- grep -q '^agent-run: ended' {job_log('mem-one')} {job_log('mem-two')}", timeout=120)
          out = guest(memberA, "agent-run --list")
          assert "out of memory: not by its own limit of 0.6G" in out, out
          assert running("mem-ship") and hosts() == before, out
          guest(memberA, "export XDG_RUNTIME_DIR=/run/user/$(id -u); for j in small ship one two; do systemctl --user stop mem-$j || true; done")

      with subtest("a hermes that execute_code starts through agent-run finds its home"):
          cell = (
              "import subprocess\n"
              "print(subprocess.run(['/run/current-system/sw/bin/agent-run', '--name', 'cell-hermes', '--',"
              " 'sh', '-c', 'echo MANAGED=$HERMES_MANAGED_DIR; hermes chat -Q -q ping'], capture_output=True, text=True))\n"
          )
          out = guest(memberA, call("execute_code", code=cell))
          assert "cell-hermes.log" in out, out
          out = job_says("cell-hermes", "^agent-run: ended")
          assert "locked-pong" in out and "ended, exit 0" in out, out
          assert re.search(r"^MANAGED=/nix/store/\S+-hermes-managed-infra$", out, re.M), out

      with subtest("the nightly bump: memberA's timer only; a run without a verdict fails"):
          memberB.fail("nixos-container run infra-space -- systemctl cat nixpkgs-bump.timer")
          memberB.fail("nixos-container run infra-space -- systemctl cat nixpkgs-bump.service")
          guest_root(memberA, "systemctl is-active nixpkgs-bump.timer")
          # 01:30 at Dave's: the zone is part of the calendar, and the
          # guest's tzdata resolves it (01:30 +07 is 18:30 UTC)
          timer = guest_root(memberA, "systemctl show -p TimersCalendar --value nixpkgs-bump.timer")
          assert "01:30:00 Asia/Bangkok" in timer, timer
          cal = guest_root(memberA, "systemd-analyze calendar '*-*-* 01:30:00 Asia/Bangkok'")
          assert "18:30:00 UTC" in cal, cal
          # it follows the gateway without being restarted with it, and a
          # switch does not start it
          deps = guest_root(memberA, "systemctl show -p Wants -p Requires -p After nixpkgs-bump.service")
          assert "Wants=hermes-agent-infra.service" in deps, deps
          assert "Requires=hermes-agent-infra.service" not in deps, deps
          assert "hermes-agent-infra.service" in deps.split("After=")[1], deps
          unit = guest_root(memberA, "systemctl cat nixpkgs-bump.service")
          assert "X-RestartIfChanged=false" in unit, unit
          # the bump's tools are on infra's PATH (the agent's terminal); the
          # guard refuses outside a jj workspace (its own test is the
          # nixpkgs-bump-guard check, the no-overlap check's
          # nixpkgs-bump-busy)
          for tool in ["nixpkgs-bump-guard", "nixpkgs-bump-nix", "nixpkgs-bump-system", "nixpkgs-bump-eval", "nixpkgs-bump-searxng-canary", "nixpkgs-bump-busy"]:
              assert guest(memberA, f"command -v {tool}").strip() == f"/run/current-system/sw/bin/{tool}", tool
          # reaches its script once, also where nix-slot gives no place (no
          # flake here: each of its five lists fails)
          for run in ["", "nix-slot --repair 'the slot line is stuck' -- ", "NIX_SLOT_HELD=1 "]:
              code, out = guest(memberA, f"cd $(mktemp -d) && {run}timeout 60 nixpkgs-bump-eval logs 2>&1", check=False)
              assert code == 1 and "nixpkgs-bump-eval: 5 failed" in out, (run, code, out)
          code, out = guest(memberA, "cd /tmp && nixpkgs-bump-guard 2>&1", check=False)
          assert code != 0 and "not in a jj workspace" in out, (code, out)
          # no bump turn in the gateway: not busy
          code, out = guest(memberA, "nixpkgs-bump-busy 2>&1", check=False)
          assert code == 1 and "cannot read" not in out, (code, out)
          # the verdict is the log's last non-empty line, exactly (hermes
          # -Q's trailing `session_id:` line aside)
          for text, ok in [("x\\nNIXPKGS-BUMP: merged\\n\\nsession_id: 20261110_013000_abc\\n", True),
                           ("NIXPKGS-BUMP: unchanged\\n", True),
                           ("NIXPKGS-BUMP: merged (one reason)\\nsession_id: x\\n", True),
                           ("NIXPKGS-BUMP: mergedx\\n", False),
                           ("NIXPKGS-BUMP: failed\\nsession_id: x\\n", False),
                           ("NIXPKGS-BUMP: merged\\nmore\\nsession_id: x\\n", False),
                           ("NIXPKGS-BUMP: merged\\nsession_id: x y\\n", False),
                           ("session_id: x\\n", False),
                           ("", False)]:
              code, out = guest(memberA, f"printf '{text}' > /tmp/v && nixpkgs-bump-verdict /tmp/v", check=False)
              assert (code == 0) == ok, (text, code, out)
          guest(memberA, "rm /tmp/v")
          # no checkout (no GitHub here): the condition skips the run
          guest_root(memberA, "systemctl start nixpkgs-bump.service")
          guest_root(memberA, "test ! -d /home/infra/nixpkgs-bump")
          guest(memberA, "mkdir /home/infra/hyperconfig")
          # a second client while one holds the lock starts nothing
          guest(memberA, "mkdir -p -m 700 /home/infra/nixpkgs-bump && touch /home/infra/nixpkgs-bump/.lock")
          before = int(guest_root(memberA, "cat ${llmRecord} | wc -l").strip())
          code, _ = memberA.execute(
              "nixos-container run infra-space -- "
              "flock /home/infra/nixpkgs-bump/.lock systemctl start nixpkgs-bump.service"
          )
          assert code != 0, code
          journal = guest_root(memberA, "journalctl -u nixpkgs-bump.service")
          assert "another run holds" in journal, journal
          assert int(guest_root(memberA, "cat ${llmRecord} | wc -l").strip()) == before
          guest_root(memberA, "systemctl reset-failed nixpkgs-bump.service")
          # the stub's answer has no verdict as its last line: failed
          # (asked by hand to build cm-pi and for a dry run: the flag
          # files reach the prompt)
          guest(memberA, "touch /home/infra/nixpkgs-bump/build-cm-pi /home/infra/nixpkgs-bump/dry-run")
          code, _ = memberA.execute("nixos-container run infra-space -- systemctl start nixpkgs-bump.service")
          assert code != 0, code
          prompt = guest(memberA, "cat /home/infra/nixpkgs-bump/last-prompt")
          assert prompt.rstrip().endswith("DRY_RUN=1\nCM_PI_BUILD=1"), prompt
          # every agent job is told to claim a fault before it repairs it
          assert "promise.py\n" in prompt and "python3 $P claim --what" in prompt, prompt
          assert "--on <file you will change>" in prompt and "never a directory" in prompt, prompt
          guest(memberA, "test ! -e /home/infra/nixpkgs-bump/build-cm-pi && test ! -e /home/infra/nixpkgs-bump/dry-run")
          report = guest(memberA, "cat /home/infra/nixpkgs-bump/*.log")
          assert "locked-pong" in report, report
          assert int(guest_root(memberA, "cat ${llmRecord} | wc -l").strip()) > before
          journal = guest_root(memberA, "journalctl -u nixpkgs-bump.service")
          assert "last line: " in journal, journal
          # hermes' own trailing session_id line is never taken for the verdict
          assert "last line: session_id" not in journal, journal
          # umask 077: the report is infra's alone
          assert guest(memberA, "stat -c %a /home/infra/nixpkgs-bump/*.log").split() == ["600"]
          # unattended: explicit toolsets, no skills, no memory
          unit = guest_root(memberA, "systemctl cat nixpkgs-bump.service")
          script = re.search(r"ExecStart=(\S+)", unit)
          assert script is not None, unit
          assert "-t terminal,file,todo,delegation,no_mcp " in guest_root(memberA, f"cat {script.group(1)}")
          # a failed run files a notice for the morning brief (OnFailure=)
          assert re.search(r"^OnFailure=.*\bnixpkgs-bump-failed-notice\.service", unit, re.M), unit
          memberA.wait_until_succeeds(
              "nixos-container run infra-space -- runuser -u infra -- decision notice --list | grep -q 'nixpkgs-bump failed on '",
              timeout=60,
          )
          memberA.sleep(5)  # the second failure's notice, too
          # drop them: the brief subtest starts from an empty registry
          guest(memberA, "decision notice --sent $(decision notice --list | grep -o 'N[0-9]*')")
          guest(memberA, "rm -r /home/infra/hyperconfig /home/infra/nixpkgs-bump")
          guest_root(memberA, "systemctl reset-failed nixpkgs-bump.service")

      with subtest("the decision registry: inbox, 08:00 curation, 09:00 brief on memberA only"):
          memberB.fail("nixos-container run infra-space -- systemctl cat decisions-brief.service")
          for unit, at in [("decisions-curate", "08:00:00"), ("decisions-brief", "09:00:00")]:
              guest_root(memberA, f"systemctl is-active {unit}.timer")
              cal = guest_root(memberA, f"systemctl show -p TimersCalendar --value {unit}.timer")
              assert f"{at} Asia/Bangkok" in cal, cal
          # the contract path other jobs write to is the persistent store
          assert guest_root(memberA, "readlink /var/lib/infra-space/decisions").strip() == "/home/infra/decisions"
          assert guest(memberA, "stat -c '%U %a' /home/infra/decisions").split() == ["infra", "700"]
          # the brief's key: memberA's guest only
          guest_root(memberA, "test -s /run/infra-space/secrets/brief-ssh")
          guest_root(memberB, "test ! -e /run/infra-space/secrets/brief-ssh")
          # edi's forced command: send and digest-json, nothing else; the
          # key is no root key there
          brief_ssh = ("ssh -F /dev/null -i /run/infra-space/secrets/brief-ssh -o IdentitiesOnly=yes "
                       "-o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/dev/null "
                       "-o GlobalKnownHostsFile=/etc/ssh/ssh_known_hosts")
          for cmd in ["id", "send x", "'send; id'", "send-nostamp x", "digest-json --dry-run", "recurring-json x"]:
              code, out = guest(memberA, f"{brief_ssh} -l fleet-brief managed {cmd} 2>&1", check=False)
              assert code != 0 and "refused" in out, (cmd, code, out)
          code, out = guest(memberA, f"{brief_ssh} -l root managed id 2>&1", check=False)
          assert code != 0 and "uid=0" not in out, out
          managed.succeed("test ! -e ${briefState}/sent.txt")

          def brief_run(expect_ok=True):
              # many starts here: past the unit's StartLimitBurst otherwise
              guest_root(memberA, "systemctl reset-failed decisions-brief.service")
              # at most one goes out per morning (./decisions.nix)
              guest(memberA, "rm -f /home/infra/decisions-brief/.sent")
              if expect_ok:
                  guest_root(memberA, "systemctl start decisions-brief.service")
              else:
                  # a failure ends in auto-restart or failed; never wait for the retry
                  guest_root(memberA, "systemctl start --no-block decisions-brief.service")
                  memberA.wait_until_succeeds("nixos-container run infra-space -- systemctl show -p SubState --value decisions-brief.service | grep -qxE 'auto-restart|failed'", timeout=120)
              state = guest_root(memberA, "systemctl show -p SubState --value decisions-brief.service").strip()
              guest_root(memberA, "systemctl stop decisions-brief.service")
              return state

          def sent(verb="send"):
              code, out = managed.execute("cat ${briefState}/sent.txt")
              if code == 0:
                  got = managed.succeed("cat ${briefState}/verb.txt").strip()
                  assert got == verb, (got, verb)
              managed.succeed("rm -f ${briefState}/sent.txt ${briefState}/verb.txt")
              return out if code == 0 else None

          # nothing open, no warnings: nothing sent
          managed.succeed("echo '[]' > ${briefState}/digest.json")
          brief_run()
          assert sent() is None
          # the digest unreadable, nothing else: still one line, sent
          # without the stamp (edi's own 09:30 digest still goes out)
          managed.succeed("echo 1 > ${briefState}/digest-rc")
          brief_run()
          out = sent("send-nostamp")
          assert out is not None and "warning digest could not be read" in out, out
          managed.succeed("rm ${briefState}/digest-rc")
          # a failed bump night: a line
          guest(memberA, "mkdir -p /home/infra/nixpkgs-bump && printf 'NIXPKGS-BUMP: failed\\nsession_id: x\\n' > /home/infra/nixpkgs-bump/$(date -u +%FT%H%MZ).log")
          brief_run()
          out = sent()
          assert out is not None and "Nightly nixpkgs bump failed last night" in out, out
          guest(memberA, "rm -r /home/infra/nixpkgs-bump")
          # the recurring tasks' section (edi's recurring-json): the stale
          # one with its age against its SLO; all fresh is one line, sent
          managed.succeed("""echo '{"tasks": [{"task": "decisions-curate", "fresh": true}, {"task": "nixpkgs-bump", "fresh": false, "what": "main nixpkgs", "problems": [{"kind": "result", "why": "old", "age": 2160000, "slo": 604800}]}]}' > ${briefState}/recurring.json""")
          brief_run()
          out = sent()
          assert out is not None and "Recurring: 1/2 fresh" in out and "- nixpkgs-bump: main nixpkgs 25d old (SLO 7d)" in out, out
          managed.succeed("""echo '{"tasks": [{"task": "decisions-curate", "fresh": true}]}' > ${briefState}/recurring.json""")
          brief_run()
          out = sent()
          assert out is not None and out.strip() == "Recurring: 1/1 fresh", out
          managed.succeed("echo 1 > ${briefState}/recurring-rc")
          brief_run()
          out = sent()
          assert out is not None and "Recurring tasks: status could not be read" in out, out
          managed.succeed("rm ${briefState}/recurring.json ${briefState}/recurring-rc")
          # any other agent job's failed last run: a line too
          guest(memberA, "mkdir -p /home/infra/security-audit && printf 'SECURITY-AUDIT: failed\\nsession_id: x\\n' > /home/infra/security-audit/$(date -u +%FT%H%MZ).log")
          brief_run()
          out = sent()
          assert out is not None and "security-audit failed in its last run" in out, out
          guest(memberA, "rm -r /home/infra/security-audit")
          # a job's inbox line, a takedown notice, a warning
          guest(memberA, """printf '%s\\n' '{"title": "Take down foo?", "severity": "critical", "options": ["a) yes", "b) no"], "source": "cve-watch", "needs_dave": "noticeable: foo stops"}' '{"title": "Keep engines off", "recommendation": "no change", "source": "research"}' '{"title": "Urgent without a reason", "severity": "critical", "recommendation": "stop it", "source": "cve-watch"}' '{"kind": "notice", "text": "stopped foo.service on bam", "source": "cve-watch"}' >> /var/lib/infra-space/decisions/inbox.jsonl""")
          guest(memberA, "decision add --title 'Buy a proxy?' --urgency low --source test --needs-dave 'money: 20 USD'")
          # without a reason to ask Dave: refused, decide it yourself
          code, out = guest(memberA, "decision add --title 'Measure first?' 2>&1", check=False)
          assert code != 0 and "decision decided" in out, (code, out)
          guest(memberA, "decision decided --title 'Move data with symlinks' --chose symlinks --why reversible --source test")
          out = guest(memberA, "decision list")
          assert "urgent" in out and "Take down foo?" in out and "Keep engines off" not in out, out
          managed.succeed("""echo '[{"alert": "Disk almost full", "host": "vit", "state": "firing", "fired": 2}]' > ${briefState}/digest.json""")
          # Telegram refused (exit 1): failed, retried later, notices kept
          managed.succeed("echo 1 > ${briefState}/send-rc")
          state = brief_run(expect_ok=False)
          assert state == "auto-restart", state  # retried in 10 min
          assert "stopped foo.service on bam" in guest(memberA, "decision notice --list")
          # maybe sent (exit 3): failed, never retried, notices kept
          managed.succeed("echo 3 > ${briefState}/send-rc")
          state = brief_run(expect_ok=False)
          assert state == "failed", state
          assert "stopped foo.service on bam" in guest(memberA, "decision notice --list")
          # ssh's own error (255) or a timeout may come after the message
          # is out: never retried either
          managed.succeed("echo 255 > ${briefState}/send-rc")
          state = brief_run(expect_ok=False)
          assert state == "failed", state
          managed.succeed("rm ${briefState}/send-rc ${briefState}/sent.txt")
          brief_run()
          out = sent()
          assert out is not None, out
          print(out)
          assert out.startswith("2 decisions waiting"), out
          assert "- URGENT: Take down foo?" in out, out
          assert "Decided for you since yesterday: 2 (e.g. Move data with symlinks, Keep engines off; ask to see all)" in out, out
          # urgent inbox line without needs_dave: neither decided nor hidden
          assert "1 unsorted (curation pending)" in out, out
          assert "vit: Disk almost full, 2x" in out, out
          assert "stopped foo.service on bam" in out, out
          # the notice went out once
          assert guest(memberA, "decision notice --list").strip() == ""
          # the curation run: the stub model gives no verdict, so it fails
          code, _ = memberA.execute("nixos-container run infra-space -- systemctl start decisions-curate.service")
          assert code != 0, code
          journal = guest_root(memberA, "journalctl -u decisions-curate.service")
          assert "last line: " in journal and "last line: session_id" not in journal, journal
          assert "decisions-curate" in guest(memberA, "cat /home/infra/decisions-curate/last-prompt")
          # its toolsets: terminal and file only
          unit = guest_root(memberA, "systemctl cat decisions-curate.service")
          script = re.search(r"ExecStart=(\S+)", unit)
          assert script is not None, unit
          assert "-t terminal,file,no_mcp " in guest_root(memberA, f"cat {script.group(1)}")
          guest_root(memberA, "systemctl reset-failed decisions-curate.service")

      with subtest("the security nights: memberA only, as infra, Dave's schedule, after the bump"):
          def waits_for(job):
              m = re.search(r"ExecStart=(\S+)", guest_root(memberA, f"systemctl cat {job}.service"))
              assert m is not None, job
              line = re.search(rf"^.*/bin/{job}-wait .*$", guest_root(memberA, f"cat {m.group(1)}"), re.M)
              assert line is not None, job
              return line.group(0)
          # the nightly deploy starts by 06:00 whatever still runs
          assert "cve-watch.service" in waits_for("auto-deploy")
          assert "cve-watch.service" not in guest_root(memberA, "systemctl show -p After --value auto-deploy.service")
          for job in ["cve-watch", "hygiene-report", "security-audit"]:
              memberB.fail(f"nixos-container run infra-space -- systemctl cat {job}.timer")
              guest_root(memberA, f"systemctl is-active {job}.timer")
              deps = guest_root(memberA, f"systemctl show -p Wants -p Requires -p After -p OnFailure {job}.service")
              assert "Wants=hermes-agent-infra.service" in deps, deps
              assert "Requires=hermes-agent-infra.service" not in deps, deps
              # after the bump, waited for in the script, which has a
              # deadline (systemd's After= has none, ./agent-job-wait.sh)
              assert "nixpkgs-bump.service" not in deps.split("After=")[1].split("\n")[0], deps
              assert "nixpkgs-bump.service" in waits_for(job), job
              assert re.search(rf"^OnFailure=.*\b{job}-failed-notice\.service", deps, re.M), deps
              assert "job-doctor-trigger.service" in deps, deps
              assert "X-RestartIfChanged=false" in guest_root(memberA, f"systemctl cat {job}.service")
              assert guest_root(memberA, f"systemctl show -p User --value {job}.service").strip() == "infra"
          # Dave's schedule at +07: CVE watch daily 02:30, hygiene Saturday
          # 03:30, audit Sunday 03:30 (19:30 / 20:30 UTC the day before)
          for job, cal, utc in [("cve-watch", "*-*-* 02:30:00 Asia/Bangkok", "19:30:00 UTC"),
                                ("hygiene-report", "Sat *-*-* 03:30:00 Asia/Bangkok", "Fri *-*-* 20:30:00 UTC"),
                                ("security-audit", "Sun *-*-* 03:30:00 Asia/Bangkok", "Sat *-*-* 20:30:00 UTC")]:
              timer = guest_root(memberA, f"systemctl show -p TimersCalendar --value {job}.timer")
              assert cal in timer, (job, timer)
              norm = guest_root(memberA, f"systemd-analyze calendar '{cal}'")
              assert utc.split()[0] in norm and utc.split()[-2] in norm, (job, norm)
          # the weekly reviews (./review-jobs.nix): same runner, Mon-Wed
          # 03:30 +07, after the bump and the CVE watch
          for job, cal, utc in [("process-review", "Mon *-*-* 03:30:00 Asia/Bangkok", "Sun *-*-* 20:30:00 UTC"),
                                ("tool-health", "Tue *-*-* 03:30:00 Asia/Bangkok", "Mon *-*-* 20:30:00 UTC"),
                                ("build-perf", "Wed *-*-* 03:30:00 Asia/Bangkok", "Tue *-*-* 20:30:00 UTC")]:
              memberB.fail(f"nixos-container run infra-space -- systemctl cat {job}.timer")
              guest_root(memberA, f"systemctl is-active {job}.timer")
              deps = guest_root(memberA, f"systemctl show -p Wants -p Requires -p After -p OnFailure {job}.service")
              assert "Wants=hermes-agent-infra.service" in deps, deps
              after = waits_for(job)
              assert "nixpkgs-bump.service" in after and "cve-watch.service" in after, after
              assert "cve-watch.service" not in deps.split("After=")[1].split("\n")[0], deps
              assert re.search(rf"^OnFailure=.*\b{job}-failed-notice\.service", deps, re.M), deps
              assert "job-doctor-trigger.service" in deps, deps
              assert "X-RestartIfChanged=false" in guest_root(memberA, f"systemctl cat {job}.service")
              assert guest_root(memberA, f"systemctl show -p User --value {job}.service").strip() == "infra"
              timer = guest_root(memberA, f"systemctl show -p TimersCalendar --value {job}.timer")
              assert cal in timer, (job, timer)
              norm = guest_root(memberA, f"systemd-analyze calendar '{cal}'")
              assert utc.split()[0] in norm and utc.split()[-2] in norm, (job, norm)
              script = re.search(r"ExecStart=(\S+)", guest_root(memberA, f"systemctl cat {job}.service"))
              assert script is not None
              assert "-s weekly-review " in guest_root(memberA, f"cat {script.group(1)}")
          # the weekly inputs bump (./inputs-bump.nix): Thursday 03:30 +07,
          # after the nightly bump and the CVE watch, waiting for their
          # locks; the other heavy jobs and job-doctor wait for its lock,
          # auto-deploy does not (its header says why)
          memberB.fail("nixos-container run infra-space -- systemctl cat inputs-bump.timer")
          guest_root(memberA, "systemctl is-active inputs-bump.timer")
          timer = guest_root(memberA, "systemctl show -p TimersCalendar --value inputs-bump.timer")
          assert "Thu *-*-* 03:30:00 Asia/Bangkok" in timer, timer
          norm = guest_root(memberA, "systemd-analyze calendar 'Thu *-*-* 03:30:00 Asia/Bangkok'")
          assert "Wed" in norm and "20:30:00 UTC" in norm, norm
          deps = guest_root(memberA, "systemctl show -p Wants -p Requires -p After -p OnFailure inputs-bump.service")
          assert "Wants=hermes-agent-infra.service" in deps, deps
          assert "Requires=hermes-agent-infra.service" not in deps, deps
          after = waits_for("inputs-bump")
          assert "nixpkgs-bump.service" in after and "cve-watch.service" in after, after
          assert re.search(r"^OnFailure=.*\binputs-bump-failed-notice\.service", deps, re.M), deps
          assert "job-doctor-trigger.service" in deps, deps
          unit = guest_root(memberA, "systemctl cat inputs-bump.service")
          assert "X-RestartIfChanged=false" in unit, unit
          assert guest_root(memberA, "systemctl show -p User --value inputs-bump.service").strip() == "infra"
          def exec_script(unit):
              m = re.search(r"ExecStart=(\S+)", unit)
              assert m is not None, unit
              return guest_root(memberA, "cat " + m.group(1))
          script = exec_script(unit)
          assert "-s inputs-bump " in script, script
          for lock in ["nixpkgs-bump.lock", "security.lock", "review.lock"]:
              assert f"/run/agent-jobs/{lock}" in script, lock
          assert "8>/run/agent-jobs/inputs-bump.lock" in script, script
          guest_root(memberA, "test -f /run/agent-jobs/inputs-bump.lock")
          for job in ["job-doctor", "nixpkgs-bump", "cve-watch", "process-review"]:
              assert "/run/agent-jobs/inputs-bump.lock" in exec_script(guest_root(memberA, f"systemctl cat {job}.service")), job
          assert "/run/agent-jobs/inputs-bump.lock" not in exec_script(guest_root(memberA, "systemctl cat auto-deploy.service"))
          # its helper is on PATH and was unit-tested at build; the guard
          # refuses outside a jj workspace
          assert guest(memberA, "command -v inputs-bump-pins").strip() == "/run/current-system/sw/bin/inputs-bump-pins"
          code, out = guest(memberA, "cd /tmp && inputs-bump-pins guard 2>&1", check=False)
          assert code != 0 and "FAIL" in out, (code, out)
          # job-doctor (./job-doctor.nix): daily 07:00 +07, and every
          # agent job's failure starts its debounced trigger, never its own
          deps = guest_root(memberA, "systemctl show -p OnFailure nixpkgs-bump.service cve-watch.service")
          assert deps.count("job-doctor-trigger.service") == 2, deps
          deps = guest_root(memberA, "systemctl show -p OnFailure --value job-doctor.service")
          assert "job-doctor-trigger" not in deps and "job-doctor-failed-notice.service" in deps, deps
          assert "07:00:00 Asia/Bangkok" in guest_root(memberA, "systemctl show -p TimersCalendar --value job-doctor.timer")
          guest_root(memberA, "systemctl is-active job-doctor-trigger.timer")
          script = re.search(r"ExecStart=(\S+)", guest_root(memberA, "systemctl cat job-doctor.service"))
          assert script is not None
          assert "-s job-doctor " in guest_root(memberA, f"cat {script.group(1)}")
          # infra may start job-doctor (the trigger) and nothing else
          status, _ = guest(memberA, "systemctl start --no-block decisions-curate.service", check=False)
          assert status != 0, status
          # the trigger ran on the bump's failure above (OnFailure=), saw
          # it, and started nothing (cap 0 here); som is not reachable
          # here: an error, never a failure
          guest_root(memberA, "systemctl start job-doctor-trigger.service")
          journal = guest_root(memberA, "journalctl -u job-doctor-trigger.service")
          assert "0 starts in 24 h" in journal or "nothing new" in journal, journal
          assert "hermes cron:" in journal, journal
          assert guest_root(memberA, "systemctl show -p ActiveState --value job-doctor.service").strip() == "inactive"
          guest(memberA, "test -s /home/infra/job-doctor/trigger-state.json")
          out = guest(memberA, "job-doctor-scan scan --config $(systemctl cat job-doctor-trigger.service | grep -o '/nix/store/[^ ]*job-doctor-scan.json')")
          assert '"failures"' in out, out
          memberB.fail("nixos-container run infra-space -- systemctl cat job-doctor.timer")

          # agent-stats reads a state.db (infra's own, read-only)
          out = guest(memberA, "agent-stats --days 1 ${lockedHome}/state.db")
          assert "tool calls" in out, out
          # an unreadable database fails it
          status, _ = guest(memberA, "agent-stats --days 1 /nonexistent/state.db", check=False)
          assert status != 0
          for tool in ["sec-collect", "sec-cve-feeds", "slot-age", "vulnix"]:
              guest(memberA, f"command -v {tool}")
          # a job waits for the bump's lock: it starts only once it is free
          guest(memberA, "mkdir /home/infra/hyperconfig")
          # The VM runs on the host's clock: within 20 min before the bump's
          # timer (01:30 +07 = 18:30 UTC) the job first waits for the bump to
          # start (agent-job.nix, `after`), up to 30 min. Hold that timer
          # here so the subtest does not depend on the time of day.
          guest_root(memberA, "systemctl stop nixpkgs-bump.timer")
          guest_root(memberA, "systemd-run --unit=hold-bump --uid=infra --gid=infra flock /run/agent-jobs/nixpkgs-bump.lock ${pkgs.coreutils}/bin/sleep 20")
          guest_root(memberA, "systemctl start --no-block cve-watch.service")
          memberA.sleep(5)
          assert "active" == guest_root(memberA, "systemctl show -p ActiveState --value hold-bump.service").strip()
          assert "activating" in guest_root(memberA, "systemctl show -p ActiveState --value cve-watch.service")
          before = int(guest_root(memberA, "cat ${llmRecord} | wc -l").strip())
          assert not guest(memberA, "ls /home/infra/cve-watch/*.log 2>/dev/null || true").strip()
          try:
              memberA.wait_until_succeeds(
                  "nixos-container run infra-space -- systemctl show -p ActiveState --value cve-watch.service | grep -qE 'failed|inactive'",
                  timeout=180,
              )
          except Exception:
              # what the job and the gateway it follows did (the job's log and journal)
              print(memberA.execute("nixos-container run infra-space -- journalctl --no-pager -n 200 "
                                    "-u cve-watch.service -u hermes-agent-infra.service")[1])
              print(memberA.execute("nixos-container run infra-space -- sh -c 'cat /home/infra/cve-watch/*.log'")[1])
              raise
          # the stub's answer is no CVE-WATCH verdict: failed, with a log
          assert int(guest_root(memberA, "cat ${llmRecord} | wc -l").strip()) > before
          journal = guest_root(memberA, "journalctl -u cve-watch.service")
          assert "last line: " in journal, journal
          prompt = guest(memberA, "cat /home/infra/cve-watch/last-prompt")
          assert "JOB=cve-watch TAG=CVE-WATCH" in prompt and "LOCAL_DATE=" in prompt, prompt
          # no machine with slots answers here; the run is told and goes on
          assert "SLOT_AGE=not read: " in prompt, prompt
          # the failed run: a notice for the brief
          memberA.wait_until_succeeds(
              "nixos-container run infra-space -- runuser -u infra -- decision notice --list | grep -q 'cve-watch failed on '",
              timeout=60,
          )
          guest(memberA, "decision notice --sent $(decision notice --list | grep -o 'N[0-9]*')")
          guest(memberA, "rm -r /home/infra/hyperconfig /home/infra/cve-watch")
          guest_root(memberA, "systemctl reset-failed cve-watch.service")
          guest_root(memberA, "systemctl start nixpkgs-bump.timer")

      with subtest("the kernel check starts the security run by itself (./patch-watch.nix)"):
          memberB.fail("nixos-container run infra-space -- systemctl cat patch-watch.timer")
          guest_root(memberA, "systemctl is-active patch-watch.timer")
          memberA.fail("nixos-container run infra-space -- systemctl cat patch-alarm.timer")
          after = guest_root(memberA, "systemctl show -p After --value patch-alarm.service")
          assert "nixpkgs-bump.service" not in after, after
          guest_root(memberA, "systemctl stop patch-watch.timer")
          kernel = guest(memberA, "ssh managed uname -r").strip()
          parts = re.match(r"(\d+)\.(\d+)(?:\.(\d+))?", kernel)
          assert parts is not None, kernel
          major, minor, patch = parts.groups("0")
          series, now = f"{major}.{minor}", int(memberA.succeed("date +%s"))
          # no network here: the feeds' cache says a newer release is three
          # days old (what a check with network leaves behind)
          def feeds(latest):
              return json.dumps({
                  "ok": {}, "exploited": {}, "records": {}, "channels": {}, "posts": [], "hot": [], "wanted": [], "seen": {},
                  "nvd_until": now, "oss_until": now,
                  "series": {series: {"latest": [int(major), int(minor), latest], "eol": False}},
                  "dates": {f"{series}.{int(patch) + 1}": now - 3 * 86400}})
          guest(memberA, "mkdir -p /home/infra/hyperconfig /home/infra/patch-watch")
          # up to date: silent
          guest(memberA, f"echo '{feeds(int(patch))}' > /home/infra/patch-watch/feeds.json")
          guest_root(memberA, "systemctl start patch-watch.service")
          st = guest(memberA, "patch-watch status")
          assert f"managed  {kernel}" in st and "behind:" not in st, st
          assert not guest(memberA, "ls /home/infra/patch-alarm 2>/dev/null || true").strip()
          # behind: the unit, as infra, starts the run (polkit), whose prompt has the finding
          guest(memberA, f"echo '{feeds(int(patch) + 1)}' > /home/infra/patch-watch/feeds.json")
          guest_root(memberA, "systemctl start patch-watch.service")
          st = guest(memberA, "patch-watch status")
          assert "behind:managed" in st, st
          memberA.wait_until_succeeds("nixos-container run infra-space -- grep -q 'behind:managed' /home/infra/patch-alarm/last-prompt", timeout=120)
          prompt = guest(memberA, "cat /home/infra/patch-alarm/last-prompt")
          assert "JOB=patch-alarm TAG=PATCH-ALARM" in prompt and "TASK_FAILED" not in prompt, prompt
          memberA.wait_until_succeeds("nixos-container run infra-space -- systemctl show -p ActiveState --value patch-alarm.service | grep -qx failed", timeout=180)
          script = exec_script(guest_root(memberA, "systemctl cat patch-alarm.service"))
          assert "-s security-night " in script, script
          # the stub model's run failed: the finding stays, and right after
          # the start nothing is started twice
          guest_root(memberA, "systemctl start patch-watch.service")
          assert "none due" in guest_root(memberA, "journalctl -u patch-watch.service -n 20")
          assert '"behind its series"' in guest(memberA, "patch-watch metrics")
          # the host's exporter reads it (./default.nix)
          memberA.succeed("systemctl start patch-watch-metrics.service")
          out = memberA.succeed("cat /run/patch-watch/patch-watch.prom")
          assert 'host="managed",bug="behind its series"' in out, out
          guest(memberA, "rm -r /home/infra/hyperconfig /home/infra/patch-alarm /home/infra/patch-watch")
          guest_root(memberA, "systemctl reset-failed patch-alarm.service")
          guest(memberA, "decision notice --sent $(decision notice --list | grep -o 'N[0-9]*')")

      with subtest("the nightly bump's nix: its own cores and jobs, from an untrusted client"):
          busybox = "${pkgs.pkgsStatic.busybox}"
          def cores_of(nix):
              expr = (
                  'derivation { name = "bump-cores"; system = builtins.currentSystem; '
                  f'builder = "''${{builtins.storePath "{busybox}"}}/bin/sh"; nonce = "{nix}"; '
                  'args = [ "-c" "echo $NIX_BUILD_CORES > $out" ]; }'
              )
              out = guest(memberA, f"{nix} build --impure --no-link --print-out-paths --expr {shlex.quote(expr)}").strip()
              return guest(memberA, f"cat {out}").strip()
          assert cores_of("nixpkgs-bump-nix") == "8"  # ./nixpkgs-bump.nix cores (the VM has 2)
          assert cores_of("nix") != "8"
          # honoured without trust: infra is no trusted user of the daemon
          assert "Trusted: 0" in guest(memberA, "nix store info 2>&1"), "infra trusted"
          memberB.fail("nixos-container run infra-space -- which nixpkgs-bump-nix")

      with subtest("the dashboard: som's nginx from the host, refused to a LAN peer, none on amy"):
          origin = "--resolve ${dashboardHost}:80:127.0.0.1 http://${dashboardHost}"
          memberA.wait_until_succeeds(f"curl -sf {origin}/api/status", timeout=180)
          providers = json.loads(memberA.succeed(f"curl -sf {origin}/api/auth/providers"))
          assert [p["name"] for p in providers["providers"]] == ["self-hosted"], providers
          # gated: no session, no config
          code = memberA.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {origin}/api/config").strip()
          assert code == "401", code
          memberA.succeed("nc -z -w 5 ${guestV4} ${toString dashboardPort}")
          managed.succeed("ip route add ${guestV4}/32 via ${nodes.memberA.networking.primaryIPAddress}")
          managed.fail("nc -z -w 5 ${guestV4} ${toString dashboardPort}")
          managed.succeed("ip route del ${guestV4}/32")
          memberB.fail("nixos-container run infra-space -- systemctl cat infra-space-dashboard.socket")
          memberB.fail("nc -z -w 5 ${guestV4} ${toString dashboardPort}")

      with subtest("on the host only root and the forwarders reach the guest"):
          for m in members.values():
              for addr in ["${guestV4}", "${guestV6}"]:
                  for port in [22, ${toString probePort}, ${toString dashboardPort}, ${toString secretPromptPort}, ${toString promptPagePort}]:
                      m.fail(f"runuser -u tenant -- nc -z -w 5 {addr} {port}")
                  m.succeed(f"nc -z -w 5 {addr} 22", f"nc -z -w 5 {addr} ${toString probePort}")
          # nginx: the dashboard port only (on v4, where the guest serves it)
          memberA.succeed("runuser -u nginx -- nc -z -w 5 ${guestV4} ${toString dashboardPort}")
          for addr in ["${guestV4}", "${guestV6}"]:
              for port in [22, ${toString probePort}]:
                  memberA.fail(f"runuser -u nginx -- nc -z -w 5 {addr} {port}")
          memberA.succeed(f"curl -sf {origin}/api/status")
          # the sshd forward (its own uid), and the replies of this host's
          # resolved to the guest
          reach_each_other()
          for m in members.values():
              out = guest_root(m, "${pkgs.dnsutils}/bin/dig +short +time=5 +tries=1 @10.235.0.1 managed").strip()
              assert out, out

      with subtest("the guest's TPM access survives a container restart without a udev event"):
          # as on an already booted host after a switch: no device event
          # sets the ACL again, the container's start must
          m = memberB
          # the guest's infra, here (its own user namespace, ../spaces/host.nix)
          uid = "${toString (nodes.memberB.containers.infra-space.privateUsers + nodes.memberB.containers.infra-space.config.space.uid)}"
          m.succeed(f"getfacl -n /dev/tpmrm0 | grep -q '^user:{uid}:rw'")
          m.succeed(f"setfacl -x u:{uid} /dev/tpmrm0")
          m.fail(f"getfacl -n /dev/tpmrm0 | grep -q '^user:{uid}:'")
          m.succeed("systemctl restart container@infra-space.service")
          m.wait_for_unit("container@infra-space.service")
          m.wait_until_succeeds("nixos-container run infra-space -- systemctl is-active multi-user.target", timeout=120)
          recipient = guest(m, "age-plugin-tpm -y ~/.config/age/identities").strip()
          out = guest(m, f"set -o pipefail; echo tpm-secret | age -r {recipient} | age -d -i ~/.config/age/identities").strip()
          assert out == "tpm-secret", out
          guest(m, "age-plugin-tpm --generate -o /tmp/identities-after-restart")

      with subtest("a change of the guest alone switches it in place; one of the host's side restarts it"):
          m = memberA
          def leader():
              return m.succeed("machinectl show infra-space -p Leader --value").strip()
          def guest_pid(unit):
              return guest_root(m, f"systemctl show -p MainPID --value {unit}").strip()
          def switch(spec):
              return m.succeed(
                  f"/run/booted-system/specialisation/{spec}/bin/switch-to-configuration test 2>&1")
          # a session's long tool command: a process of the guest's own
          # that no unit of the switch owns
          guest_root(m, "systemd-run --unit=session-marker sleep infinity")
          marker = guest_pid("session-marker.service")
          gateway = guest_pid("hermes-agent-infra.service")
          dashboard = guest_pid("hermes-dashboard-infra.service")
          def session_ids():
              # the last column, the id (the rest has relative times)
              # (hermes 1.0 hides automated sessions, `chat -Q` ones included, without --all)
              return {l.split()[-1] for l in guest(m, "hermes sessions list --all").splitlines() if l.strip()}
          sessions = session_ids()
          # at least the one `hermes chat` above
          assert len(sessions) > 1, sessions
          before = leader()
          out = switch("guest-change")
          print(out)
          assert "reloading the following units: " in out and "container@infra-space.service" in out.split("reloading the following units: ")[1].splitlines()[0], out
          assert "container@infra-space.service" not in "".join(
              l for l in out.splitlines() if l.startswith(("stopping the following", "restarting the following", "starting the following"))), out
          m.succeed("systemctl is-active container@infra-space.service")
          assert leader() == before, (before, leader())
          assert guest_root(m, "cat /etc/infra-space-guest-change").strip() == "changed"
          system = m.succeed("grep ^SYSTEM_PATH= /etc/nixos-containers/infra-space.conf").strip().split("=", 1)[1]
          assert guest_root(m, "readlink -f /run/current-system").strip() == system, system
          assert guest_pid("session-marker.service") == marker
          assert guest_pid("hermes-agent-infra.service") == gateway
          assert guest_pid("hermes-dashboard-infra.service") == dashboard
          assert session_ids() >= sessions, (sessions, session_ids())
          guest(memberA, "hermes chat -Q -q ping")
          # the host's side of the container: a restart, as before. An
          # agent job's run it cut off (./agent-job.nix, Restarts) goes on
          # after it and must not hold the guest's boot, so the container's
          # start on the host: the container is up while the run still goes
          # (its follower first gives the restarted gateway 120 s)
          guest(m, "mkdir -p /home/infra/hyperconfig /home/infra/cve-watch")
          guest(m, "echo 'session_id: cut-off-run' > /home/infra/cve-watch/cut.log")
          guest(m, "printf 'start=%s\\nlog=%s\\nresumes=0\\n' $(date +%s) /home/infra/cve-watch/cut.log > /home/infra/cve-watch/.running")
          out = switch("host-change")
          print(out)
          m.wait_for_unit("container@infra-space.service")
          m.wait_until_succeeds(
              "nixos-container run infra-space -- systemctl show -p ActiveState --value cve-watch.service | grep -qx activating", timeout=60)
          m.wait_until_succeeds(
              "nixos-container run infra-space -- grep -q 'resuming session cut-off-run' /home/infra/cve-watch/cut.log", timeout=30)
          guest_root(m, "systemctl stop cve-watch.service")
          guest_root(m, "systemctl reset-failed cve-watch.service || true")
          guest(m, "rm -r /home/infra/hyperconfig /home/infra/cve-watch")
          m.wait_until_succeeds("nixos-container run infra-space -- systemctl is-active multi-user.target", timeout=120)
          assert leader() != before
          m.fail("nixos-container run infra-space -- systemctl is-active session-marker.service")
          guest_root(m, "test ! -e /etc/infra-space-guest-change")
          m.wait_until_succeeds(
              "nixos-container run infra-space -- systemctl is-active hermes-agent-infra.service", timeout=300)
          # the conversation history survives either way
          assert session_ids() >= sessions, (sessions, session_ids())

      with subtest("a planned job survives restarts of hermes and of the container, and runs once"):
          def at_of(name):
              return json.loads(guest(memberA, f"cat ~/.local/state/agent-run/{name}.json"))["at"]
          def plan(name, when):
              guest(memberA, f"cd ~ && agent-run --name {name} {when} -- bash -c 'date +%s >> ~/ran-{name}'")
          plan("plan-late", "--in 45s")
          plan("plan-off", "--in 45s")
          plan("plan-next", "--in 6m")
          guest(memberA, "agent-run --cancel plan-off")
          guest(memberA, "cd ~ && PATH=/gone:/run/current-system/sw/bin agent-run --name plan-path --in 5s -- sh -c 'command -v rg'")
          out = job_says("plan-path", "^agent-run: ended, exit 0")
          assert re.search(r"^/nix/store/\S+/bin/rg$", out, re.M), out
          late, next_ = at_of("plan-late"), at_of("plan-next")
          guest_root(memberA, "systemctl restart hermes-agent-infra.service")
          out = guest(memberA, "agent-run --list")
          assert re.search(r"^plan-next  planned for \S+ [0-9:]+[+-]\d\d:\d\d ", out, re.M), out
          memberA.succeed("systemctl stop container@infra-space.service")
          memberA.succeed(f"while [ $(date +%s) -le {late + 1} ]; do sleep 1; done")
          memberA.succeed("systemctl start container@infra-space.service")
          up = int(memberA.succeed("date +%s"))
          job_says("plan-late", "^agent-run: ended, exit 0")
          out = guest(memberA, "agent-run --list")
          assert "plan-next  planned for" in out, out
          memberA.wait_until_succeeds(
              f"nixos-container run infra-space -- grep -q '^agent-run: ended, exit 0' {job_log('plan-next')}", timeout=420)
          ran = {n: [int(t) for t in guest(memberA, f"cat ~/ran-{n} 2>/dev/null || true").split()]
                 for n in ("plan-late", "plan-off", "plan-next")}
          assert len(ran["plan-late"]) == 1 and ran["plan-late"][0] > late, (ran, late, up)
          assert ran["plan-off"] == [], ran
          assert len(ran["plan-next"]) == 1 and 0 <= ran["plan-next"][0] - next_ <= 10, (ran, next_)
          # a timer by hand: the agent's terminal names agent-run; other uses stay quiet
          memberA.wait_until_succeeds(
              "nixos-container run infra-space -- systemctl is-active hermes-agent-infra.service", timeout=300)
          out = guest(memberA, call("terminal", command="systemd-run --user --collect --on-active=1h --unit=by-hand true; systemctl --user stop by-hand.timer"))
          assert "agent-run --name NAME --at" in out and "by-hand.timer" in out, out
          out = guest(memberA, call("terminal", command="systemd-run --user --collect --wait echo --on-error; echo rc=$?"))
          assert "rc=0" in out and "hint:" not in out, out

      with subtest("GC roots on the host for the guest's builds: rooted ones survive a GC, invalid requests are refused"):
          # Last: the GCs below drop whatever earlier subtests left unrooted.
          m = memberA
          roots = "/nix/var/nix/gcroots/infra-space"
          busybox = "${pkgs.pkgsStatic.busybox}"
          # the test builds' builder (additionalPaths, no root of its own)
          m.succeed(f"ln -sfn {busybox} /nix/var/nix/gcroots/test-busybox")
          guest_root(m, "test -S /run/infra-space-gcroots/socket")

          socat = "${pkgs.socat}/bin/socat"

          def sys_expr(machine, n):
              # a system with a build-only input: the toolchain is read at
              # build time, its path not kept in the output
              sh = f'"''${{builtins.storePath "{busybox}"}}/bin/sh"'
              tool = (f'derivation {{ name = "{machine}-toolchain-{n}"; system = builtins.currentSystem; '
                      f'builder = {sh}; args = [ "-c" "echo tool-{n} > $out" ]; }}')
              return (f'(let tool = {tool}; in derivation {{ name = "nixos-system-{machine}-{n}"; '
                      f'system = builtins.currentSystem; builder = {sh}; '
                      f'args = [ "-c" "read t < ''${{tool}}; echo $t system > $out" ]; }} // {{ inherit tool; }})')

          def ev(e):
              return guest(m, f"nix eval --impure --raw --expr {shlex.quote(e)}").strip()

          def build(machine, n, link=None):
              """(system, its .drv, the toolchain's output)"""
              e = sys_expr(machine, n)
              out_link = f"--out-link {link}" if link else "--no-link"
              out = guest(m, f"nix build --impure {out_link} --print-out-paths --expr {shlex.quote(e)}").strip()
              return out, ev(e + ".drvPath"), ev(e + ".tool.outPath")

          def gc():
              m.succeed("nix-collect-garbage >&2")

          def valid(path):
              return m.execute(f"nix-store --check-validity {path}")[0] == 0

          def request(line):
              return guest(m, f"printf '%s\\n' {shlex.quote(line)} | {socat} -t 30 - UNIX-CONNECT:/run/infra-space-gcroots/socket").strip()

          # the guest's own result link and pins count here too
          # (../guest-gcroots, tested there), until they are gone
          v0, _, _ = build("testbox", "0", link="/home/infra/result-testbox-0")
          vpin, _, _ = build("testbox", "pin")
          out = guest(m, f"infra-space-gcroot pin tool {vpin}")
          assert out.strip().endswith(": kept"), out
          m.succeed("systemctl start guest-gcroots.service && systemctl start guest-gcroots.service")
          gc()
          assert valid(v0) and valid(vpin), (v0, vpin)
          out = guest(m, "infra-space-gcroot list")
          assert "/home/infra/gcroots/tool -> " + vpin in out and "/home/infra/result-testbox-0 -> " + v0 in out, out
          guest(m, "rm /home/infra/result-testbox-0 && infra-space-gcroot unpin tool")
          m.succeed("systemctl start guest-gcroots.service && systemctl start guest-gcroots.service")
          gc()
          assert not valid(v0) and not valid(vpin), (v0, vpin)
          m.fail("runuser -u tenant -- cat /run/infra-space-gcroots/links.json")

          # built, not merged: a candidate outlives a GC without a link of
          # the guest's, for its days
          def candidates(machine):
              return set(m.succeed(f"find {roots}/{machine}/candidate -mindepth 1 -maxdepth 1 -type l -exec readlink {{}} +").split())

          c = [build("testbox", f"1c{i}")[0] for i in range(3)]
          for p in c[:2]:
              out = guest(m, f"infra-space-gcroot candidate testbox {p}")
              assert out.startswith("ok testbox: candidate " + p), out
          gc()
          assert valid(c[0]) and valid(c[1]) and not valid(c[2]), c
          m.fail(f"test -e {roots}/testbox/current")
          m.succeed("systemctl start systemd-tmpfiles-clean.service")
          assert candidates("testbox") == set(c[:2])
          # the newest two
          c2, _, _ = build("testbox", "1c3")
          guest(m, f"infra-space-gcroot candidate testbox {c2}")
          assert candidates("testbox") == {c[1], c2}, candidates("testbox")
          # past its days; asking again starts anew
          m.succeed(f"touch -h -d '-4 days' {roots}/testbox/candidate/*")
          guest(m, f"infra-space-gcroot candidate testbox {c2}")
          m.succeed("systemctl start systemd-tmpfiles-clean.service")
          assert candidates("testbox") == {c2}, candidates("testbox")
          gc()
          assert valid(c2) and not valid(c[0]) and not valid(c[1])
          # a result link to it costs the guest's share nothing
          guest(m, f"nix-store --realise {c2} --add-root /home/infra/result-cand")
          m.succeed("systemctl start guest-gcroots.service && systemctl start guest-gcroots.service")
          m.succeed("systemctl start guest-gcroots-account.service && systemctl start guest-gcroots-account.service")
          links = json.loads(m.succeed("cat /run/infra-space-gcroots/links.json"))
          assert [r["bytes"] for r in links if r["store"] == c2] == [0], links
          guest(m, "rm /home/infra/result-cand")
          # while a collection holds the lock, both of two requests are
          # linked at once, before they wait
          w = [build("testbox", f"1w{i}")[0] for i in range(2)]
          m.succeed("systemd-run --unit=hold-gc-lock ${pkgs.util-linux}/bin/flock -x /nix/var/nix/gc.lock ${pkgs.coreutils}/bin/sleep 600")
          m.wait_until_succeeds("! flock -n -s /nix/var/nix/gc.lock true", timeout=30)
          for i, p in enumerate(w):
              guest_root(m, f"systemd-run --uid=infra --unit=cand{i} --collect /run/current-system/sw/bin/infra-space-gcroot candidate testbox {p}")
          for p in w:
              m.wait_until_succeeds(f"test -L {roots}/testbox/candidate/$(basename {p})", timeout=60)
          m.succeed("systemctl stop hold-gc-lock.service")
          m.wait_until_succeeds("! systemctl list-units --plain --no-legend 'infra-space-gcroot@*' | grep -q .", timeout=60)
          assert candidates("testbox") == set(w), candidates("testbox")
          # the bump's command: built and rooted in one step
          guest(m, "mkdir /home/infra/fl")
          fl = ("{ outputs = _: { nixosConfigurations.testbox.config.system.build.toplevel = "
                + sys_expr("testbox", "1f").replace("builtins.currentSystem", '"x86_64-linux"')
                # a flake is evaluated pure, which has no storePath
                .replace(f'builtins.storePath "{busybox}"', f'builtins.appendContext "{busybox}" {{ "{busybox}" = {{ path = true; }}; }}')
                + "; }; }")
          guest(m, f"printf %s {shlex.quote(fl)} > /home/infra/fl/flake.nix")
          guest(m, "cd /home/infra/fl && nixpkgs-bump-system testbox")
          built = guest(m, "readlink /home/infra/fl/result-testbox").strip()
          assert built in candidates("testbox"), candidates("testbox")
          guest(m, "rm -r /home/infra/fl")
          gc()
          assert valid(built)

          # a plain machine: current and previous, its runtime closure only
          b1, _, b1tool = build("testbox", "1")
          assert valid(b1tool), b1tool
          out = guest(m, f"infra-space-gcroot testbox {b1}")
          assert out.startswith("ok testbox: current " + b1), out
          b2, b2drv, _ = build("testbox", "2")
          # the .drv form too, and the same system again changes nothing
          for _ in range(2):
              out = guest(m, f"infra-space-gcroot testbox {b2drv}")
              assert f"current {b2}, previous {b1}" in out, out
          b3, _, _ = build("testbox", "3", link="/home/infra/result-testbox-3")
          out = guest(m, "infra-space-gcroot testbox /home/infra/result-testbox-3")
          assert f"current {b3}, previous {b2}" in out, out
          m.succeed(f"test \"$(readlink {roots}/testbox/current)\" = {b3}",
                    f"test \"$(readlink {roots}/testbox/previous)\" = {b2}",
                    f"test ! -e {roots}/testbox/closure")

          # the slow cross machine: plus the whole build closure of current
          p1, p1drv, p1tool = build("testpi", "1")
          out = guest(m, f"infra-space-gcroot testpi {p1}")
          assert "build closure" in out, out
          m.succeed(f"test -L {roots}/testpi/closure/$(basename {p1tool})",
                    f"test -L {roots}/testpi/closure/$(basename {p1drv})")
          # neither the guest nor a host user can touch the roots
          for path in [roots, f"{roots}/testpi", f"{roots}/testpi/closure"]:
              assert m.succeed(f"stat -c '%U %a' {path}").strip() == "root 755", path

          # candidates leave current and previous alone; merged, it is none
          k, _, ktool = build("testpi", "1k")
          out = guest(m, f"infra-space-gcroot candidate testpi {k}")
          assert "build closure" in out, out
          m.succeed(f"test \"$(readlink {roots}/testpi/current)\" = {p1}")
          b4, _, _ = build("testbox", "4")
          guest(m, f"infra-space-gcroot candidate testbox {b4}")
          m.succeed(f"test \"$(readlink {roots}/testbox/current)\" = {b3}",
                    f"test \"$(readlink {roots}/testbox/previous)\" = {b2}")
          gc()
          assert valid(b4) and valid(k) and valid(ktool)
          # merged: current with its closure, the candidate and its closure gone
          guest(m, f"infra-space-gcroot testpi {k}")
          assert candidates("testpi") == set(), candidates("testpi")
          m.succeed(f"test ! -e {roots}/testpi/candidate/closure && test -L {roots}/testpi/closure/$(basename {ktool})")
          guest(m, f"infra-space-gcroot testpi {p1}")
          guest(m, f"infra-space-gcroot candidate testbox {b3} && infra-space-gcroot testbox {b3}")
          assert candidates("testbox") == {b4}, candidates("testbox")

          gc()
          for path in [b3, b2, p1, p1tool, p1drv]:
              assert valid(path), path
          # dropped from previous, and build-only paths of a plain machine
          for path in [b1, b1tool]:
              assert not valid(path), path

          # a new testpi: the old closure goes, the old system stays as previous
          p2, _, p2tool = build("testpi", "2")
          guest(m, f"infra-space-gcroot testpi {p2}")
          gc()
          for path in [p2, p2tool, p1]:
              assert valid(path), path
          assert not valid(p1tool), p1tool

          # refused: anything but a built nixos system of a known machine
          unbuilt = ev(sys_expr("testbox", "9") + ".drvPath")
          before = m.succeed(f"find {roots} | sort")
          assert request(f"testbox {unbuilt} candidate").startswith("refused: not built")
          fake = "/nix/store/" + "a" * 32 + "-nixos-system-testbox-1.drv"
          for line, why in [
              (f"evil {b2drv}", "unknown machine"),
              (f"../testbox {b2drv}", "unknown machine"),
              (f"testpi {b2drv}", "not a nixos system derivation of testpi"),
              (f"testbox {b2}", "not a nixos system derivation"),
              ("testbox /nix/store/../../etc/nixos-system-testbox-1.drv", "not a nixos system derivation"),
              (f"testbox {fake}", "no such derivation"),
              (f"testbox {unbuilt}", "not built"),
              (f"testbox {b2drv} extra", "expected"),
              ("", "expected"),
          ]:
              out = request(line)
              assert out.startswith("refused: ") and why in out, (line, out)
          code, out = guest(m, "infra-space-gcroot testbox " + unbuilt + " 2>&1", check=False)
          assert code != 0 and "not built" in out, out
          assert m.succeed(f"find {roots} | sort") == before
          # only root and the guest's infra may connect
          m.fail(f"runuser -u tenant -- {socat} -t 5 - UNIX-CONNECT:/run/infra-space-gcroots/socket </dev/null")
          # nothing at all: refused too
          out = guest(m, f"{socat} -t 30 - UNIX-CONNECT:/run/infra-space-gcroots/socket </dev/null").strip()
          assert out.startswith("refused: no request"), out
          m.succeed("rm /nix/var/nix/gcroots/test-busybox")

      with subtest("clan-secret-prompt: Dave's value into the vars store, nowhere else"):
          import re, secrets, urllib.parse
          m = memberA
          store = "/home/infra/clan-secrets"
          remote = "/home/infra/secrets-remote.git"
          service = "http://${guestV4}:${toString secretPromptPort}"
          origin = "--resolve ${dashboardHost}:80:127.0.0.1 http://${dashboardHost}"
          # a clan flake's generators, as the tool reads them (nix eval)
          flake = "/home/infra/testclan"
          flake_nix = """{ outputs = _: { nixosConfigurations.testbox.config.clan.core.vars.generators = {
            api.files = { token = { }; pub.secret = false; };
            wifi = { files.psk = { }; prompts.psk = { description = "password of the test Wi-Fi"; type = "hidden"; persist = true; }; };
            wifi2 = { files.psk = { }; prompts.psk = { description = "another Wi-Fi"; type = "hidden"; persist = true; }; };
            tls = { files.key = { }; prompts.key = { description = "a PEM key"; type = "multiline-hidden"; persist = true; }; };
            fail.files.x = { };
            hang.files.x = { };
          }; }; }"""
          guest(m, f"mkdir -p {flake} && cd {flake} && printf %s {shlex.quote(flake_nix)} > flake.nix && git init --quiet && git add flake.nix && git commit --quiet -m flake")
          m.wait_until_succeeds(f"curl -sf {origin}/api/status", timeout=180)
          m.wait_until_succeeds("nixos-container run infra-space -- systemctl is-active clan-secret-prompt.service", timeout=60)
          assert guest_root(m, "systemctl show -p User --value clan-secret-prompt.service").strip() == "infra"
          memberB.fail("nixos-container run infra-space -- which clan-secret-prompt")

          def ask(args, env=""):
              out = guest(m, f"{env} clan-secret-prompt --flake {flake} {args} 2>/dev/null").strip()
              match = re.fullmatch(r"http://${dashboardHost}/secret/([0-9a-f]{32})", out)
              assert match, out
              return match.group(1)

          def page(rid):
              return m.succeed(f"curl -s {service}/secret/{rid}")

          def post(rid, fields, headers=""):
              # the body from a file: no value in any command line
              body = urllib.parse.urlencode(fields)
              m.succeed(f"install -m 0600 /dev/null /tmp/body && printf %s '{body}' > /tmp/body")
              out = m.succeed(f"curl -s -o /tmp/answer -w '%{{http_code}}' {headers} -H 'Content-Type: application/x-www-form-urlencoded' --data-binary @/tmp/body {service}/secret/{rid}; rm /tmp/body")
              return int(out), m.succeed("cat /tmp/answer; rm /tmp/answer")

          def token(rid):
              match = re.search(r'name="token" value="([^"]+)"', page(rid))
              assert match, rid
              return match.group(1)

          def wait(rid):
              return guest(m, f"clan-secret-prompt --wait {rid} --timeout 60", check=False)[1].strip()

          def decrypt(machine, gen, file):
              return guest(m, f"age -d -i ~/.config/age/identities {store}/clan-vars/per-machine/{machine}/{gen}/{file}/{file}.age")

          value = "v4lue-" + secrets.token_hex(12)

          # a request: only its URL; its file infra's alone
          rid = ask("testbox api token")
          assert guest_root(m, "stat -c '%a %U' /run/clan-secret-prompt").strip() == "700 infra"
          assert guest_root(m, f"stat -c '%a %U' /run/clan-secret-prompt/{rid}.json").strip() == "600 infra"
          html = page(rid)
          assert "testbox" in html and "api/token" in html and "not set yet" in html, html

          # behind the dashboard's login: without a session nginx sends
          # the browser to the sign-in (and back), the service never sees it
          out = m.succeed(f"curl -s -o /dev/null -w '%{{http_code}} %{{redirect_url}}' {origin}/secret/{rid}").split()
          assert out == ["302", "http://${dashboardHost}/login?next=/secret/" + rid], out
          body = urllib.parse.urlencode({"token": token(rid), "v0": value, "v0_confirm": value})
          m.succeed(f"install -m 0600 /dev/null /tmp/body && printf %s '{body}' > /tmp/body")
          code = m.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -H 'Content-Type: application/x-www-form-urlencoded' --data-binary @/tmp/body {origin}/secret/{rid}; rm /tmp/body").strip()
          assert code == "302", code
          # a forged session cookie neither
          code = m.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -b hermes_session_at=forged {origin}/secret/{rid}").strip()
          assert code != "200", code
          # a real session (signed by the test's issuer for the allowed
          # group): the page, through nginx. The access-token cookie: the
          # __Host- one wins over a bare one, whatever their order
          guest_root(m, "curl -sf -o /run/test-at http://127.0.0.1:${toString oidcPort}/mint")
          at = guest_root(m, "cat /run/test-at").strip()
          def via_nginx(rid, cookie, extra=""):
              return m.succeed(f"curl -s -o /tmp/answer -w '%{{http_code}}' -H {shlex.quote('Cookie: ' + cookie)} {extra} {origin}/secret/{rid}").strip()
          assert via_nginx(rid, f"hermes_session_at={at}") == "200"
          assert "api/token" in m.succeed("cat /tmp/answer; rm /tmp/answer")
          assert via_nginx(rid, f"hermes_session_at=forged; __Host-hermes_session_at={at}") == "200"
          assert via_nginx(rid, f"__Host-hermes_session_at=forged; hermes_session_at={at}") == "302"
          # only the id-shaped page: the rest of the service stays unreachable
          code = m.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {origin}/secret/{rid}x").strip()
          assert code != "200", code

          # the port: nginx (the host's veth address) only; inside the guest
          # infra is reset by the owner gate, root refused by the service
          rc, _ = guest(m, f"curl -s -o /dev/null --max-time 5 {service}/secret/{rid}", check=False)
          assert rc != 0, rc
          assert guest_root(m, f"curl -s -o /dev/null -w '%{{http_code}}' {service}/secret/{rid}").strip() == "403"
          m.succeed("runuser -u nginx -- nc -z -w 5 ${guestV4} ${toString secretPromptPort}")

          # the prompt page, behind the same login: nothing without a session
          prompts = "http://${guestV4}:${toString promptPagePort}/prompts"
          guest_root(m, "systemctl is-active prompt-page.socket root-only-ports.service")
          for cookie in ["", "-b hermes_session_at=forged"]:
              out = m.succeed(f"curl -s -o /tmp/answer -w '%{{http_code}} %{{redirect_url}}' {cookie} {origin}/prompts").split()
              assert out == ["302", "http://${dashboardHost}/login?next=/prompts"], out
              assert "system prompt" not in m.succeed("cat /tmp/answer; rm /tmp/answer").lower()

          def prompts_page(extra=""):
              code = m.succeed(f"curl -s -D /tmp/headers -o /tmp/answer -w '%{{http_code}}' -H {shlex.quote('Cookie: hermes_session_at=' + at)} {extra} {origin}/prompts").strip()
              return code, m.succeed("cat /tmp/headers; rm /tmp/headers").lower(), m.succeed("cat /tmp/answer; rm /tmp/answer")

          # with one: the prompt hermes stored for its newest session
          stored = guest(m, "newest-prompt ${lockedHome}/state.db").strip()
          code, headers, html = prompts_page()
          assert code == "200", (code, html[-2000:], guest_root(m, "journalctl -u 'prompt-page@*' --no-pager -n 30"))
          assert len(stored) > 200 and stored in html, (stored, html[-3000:])
          assert "cache-control: no-store" in headers and "default-src 'none'" in headers, headers
          # again, from its cache; HEAD too
          guest_root(m, "test -s /run/prompt-page/page.html")
          assert prompts_page()[0] == "200"
          out = m.succeed(f"curl -sI -H {shlex.quote('Cookie: hermes_session_at=' + at)} {origin}/prompts")
          assert " 200" in out.splitlines()[0], out
          # read-only
          for extra in ["-X POST", "-X PUT", "-X DELETE", "--data x=1"]:
              code, _, html = prompts_page(extra)
              assert code == "405" and stored not in html, (extra, code)
          # its process sees the database and the store, nothing else of
          # infra's, and has no network (the same unit, another program)
          guest_root(m, "systemctl start prompt-page@probe.service")
          seen = guest_root(m, "journalctl -u prompt-page@probe.service -o cat --no-pager")
          print(seen)
          assert "SQLite format 3" in seen and "not writable" in seen, seen
          sees = {k: v.split() for k, _, v in (line.partition(":") for line in seen.splitlines())}
          assert set(sees["hermes"]) == {"${lockedHome}/state.db" + s for s in ["", "-wal", "-shm"]}, seen
          assert not [f for f in sees["elsewhere"] if f.startswith(("/etc", "/home", "/root"))], seen
          assert "/run/prompt-page" in sees["elsewhere"] and "/run/clan-secret-prompt" not in sees["elsewhere"], seen
          assert "host0" not in seen and "eth0" not in seen, seen
          # nothing left behind per request
          guest_root(m, "bash -c '! ls -d /run/confinement/prompt-page@*'")
          # its port: as the secret page's
          rc, _ = guest(m, f"curl -s -o /dev/null --max-time 5 {prompts}", check=False)
          assert rc != 0, rc
          assert guest_root(m, f"curl -s -o /dev/null -w '%{{http_code}}' {prompts}").strip() == "403"
          memberB.fail("nixos-container run infra-space -- systemctl cat prompt-page.socket")

          # refused: another page's post, a wrong token, unconfirmed values
          code, _ = post(rid, {"token": token(rid), "v0": value, "v0_confirm": value}, "-H 'Sec-Fetch-Site: cross-site'")
          assert code == 403, code
          code, _ = post(rid, {"token": token(rid), "v0": value, "v0_confirm": value}, "-H 'Origin: https://evil.example'")
          assert code == 403, code
          code, _ = post(rid, {"token": "wrong", "v0": value, "v0_confirm": value})
          assert code == 400, code
          code, _ = post(rid, {"token": token(rid), "v0": value, "v0_confirm": value + "x"})
          assert code == 400, code
          guest(m, f"test ! -e {store}/clan-vars/per-machine/testbox/api")

          # Dave's answer: set, encrypted, committed and pushed. Sent as a
          # browser does from this no-referrer page: Origin null, but
          # Sec-Fetch-Site same-origin.
          code, html = post(rid, {"token": token(rid), "v0": value, "v0_confirm": value}, "-H 'Origin: null' -H 'Sec-Fetch-Site: same-origin'")
          assert code == 200 and "Stored" in html, (code, html)
          assert wait(rid) == "set"
          assert decrypt("testbox", "api", "token") == value
          assert guest(m, f"git -C {store} rev-parse main") == guest(m, f"git -C {remote} rev-parse main")
          assert guest(m, "cat ~/clan-argv").split() == ["vars", "set", "--flake", flake, "testbox", "api/token"]
          # used up
          code, _ = post(rid, {"token": "x", "v0": "other", "v0_confirm": "other"})
          assert code == 410, code
          assert "answered already" in page(rid)
          assert decrypt("testbox", "api", "token") == value
          # the next request for it says a value is there
          rid2 = ask("testbox api token")
          assert "a value is set already" in page(rid2)
          assert guest(m, f"clan-secret-prompt --cancel {rid2}").strip() == "cancelled"
          assert wait(rid2) == "cancelled"

          # one lock per request for every state change: while it is held
          # (here by infra), a submission and --cancel both wait; the
          # submission then wins and --cancel reports it
          rid2 = ask("testbox api token")
          tok2 = token(rid2)
          guest_root(m, f"systemd-run --uid=infra --unit=sp-lockholder ${pkgs.util-linux}/bin/flock /run/clan-secret-prompt/{rid2}.lock ${pkgs.coreutils}/bin/sleep 10")
          m.succeed("sleep 1")
          guest_root(m, "systemctl is-active sp-lockholder.service")
          rc, _ = guest(m, f"timeout 3 clan-secret-prompt --cancel {rid2}", check=False)
          assert rc == 124, rc
          body = urllib.parse.urlencode({"token": tok2, "v0": value, "v0_confirm": value})
          m.succeed(f"install -m 0600 /dev/null /tmp/body && printf %s '{body}' > /tmp/body")
          code = m.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -H 'Content-Type: application/x-www-form-urlencoded' --data-binary @/tmp/body {service}/secret/{rid2}; rm /tmp/body").strip()
          assert code == "200", code
          assert guest(m, f"clan-secret-prompt --cancel {rid2}").strip() == "set"

          # bound to the var it names: no public, unknown or foreign var
          for args in ["testbox api pub", "testbox api nope", "nobox api token", "testbox nope", "testbox api",
                       "'testbox;x' api token", "test.box api token", "testbox a.b", "testbox api token --reason " + "x" * 301]:
              rc, out = guest(m, f"clan-secret-prompt --flake {flake} {args} 2>&1", check=False)
              assert rc != 0 and "/secret/" not in out, (args, out)
          code, _ = post("0" * 32, {"token": "x", "v0": "a", "v0_confirm": "a"})
          assert code == 404, code

          # expired
          rid3 = ask("testbox api token", env="CLAN_SECRET_PROMPT_TTL=1")
          m.succeed("sleep 2")
          assert wait(rid3) == "expired"
          code, _ = post(rid3, {"token": "x", "v0": "late", "v0_confirm": "late"})
          assert code == 410, code

          # a generator asked as a whole: its prompts set, then it runs
          rid4 = ask("testbox wifi")
          assert "password of the test Wi-Fi" in page(rid4)
          code, _ = post(rid4, {"token": token(rid4), "v0": value + "-wifi", "v0_confirm": value + "-wifi"})
          assert code == 200, code
          assert wait(rid4) == "set"
          assert decrypt("testbox", "wifi", "psk") == value + "-wifi"
          assert guest(m, "cat ~/clan-generated").split() == ["testbox", "--generator", "wifi"]
          # an existing generator is not generated again: refused at the
          # request, and at the submission if it appeared meanwhile
          rc, out = guest(m, f"clan-secret-prompt --flake {flake} testbox wifi 2>&1", check=False)
          assert rc != 0 and "exists already" in out and "--regenerate" in out, out
          rid4 = ask("testbox wifi2")
          tok4 = token(rid4)
          guest(m, f"mkdir -p {store}/clan-vars/per-machine/testbox/wifi2/psk && touch {store}/clan-vars/per-machine/testbox/wifi2/psk/psk.age")
          code, html = post(rid4, {"token": tok4, "v0": value + "-w2", "v0_confirm": value + "-w2"})
          assert code == 409 and "exists already" in html, (code, html)
          assert wait(rid4).startswith("error: refused"), rid4
          guest(m, f"rm -r {store}/clan-vars/per-machine/testbox/wifi2")

          # what Dave sees is what is stored: a change of the flake between
          # the request and the submission refuses it (nothing written)
          rid6 = ask("testbox api token")
          tok6 = token(rid6)
          guest(m, f"sed -i 's/api.files = {{ token = {{ }};/api.files = {{ token.secret = false;/' {flake}/flake.nix && grep -q 'token.secret = false' {flake}/flake.nix")
          before = guest(m, f"git -C {store} rev-parse main")
          code, html = post(rid6, {"token": tok6, "v0": value + "-toctou", "v0_confirm": value + "-toctou"})
          assert code == 409 and "changed since the agent asked" in html, (code, html)
          assert wait(rid6).startswith("error: refused: the flake or the generator changed"), rid6
          assert guest(m, f"git -C {store} rev-parse main") == before
          guest(m, f"git -C {flake} checkout --quiet flake.nix")

          # clan's failure: the agent gets the exit status only, never
          # clan's output; Dave's page gets it, the value scrubbed; a
          # multi-line value too
          multi = f"{value}-m1\n{value}-m2"
          rid5 = ask("testbox fail x")
          code, html = post(rid5, {"token": token(rid5), "v0": multi, "v0_confirm": multi})
          assert code == 500 and value not in html and "&lt;redacted&gt;" in html, (code, html)
          assert wait(rid5) == "error: clan vars set failed (exit 1)"

          # a stuck clan: killed whole after the timeout (30 s here), the
          # request ends in error, no clan left holding the store's lock
          rid7 = ask("testbox hang x")
          code, _ = post(rid7, {"token": token(rid7), "v0": value + "-hang", "v0_confirm": value + "-hang"})
          assert code == 500, code
          assert wait(rid7) == "error: clan vars set timed out"
          guest_root(m, "sh -c '! pgrep -f \"sleep 60[1]\"'")

          # with Dave's session through nginx: a 200 KiB value (in memory
          # all the way: no nginx temp file, no "buffered to a temporary
          # file" warning) and a multi-line one (masked textarea, CRLF as
          # the browser sends it, stored with LF)
          def nginx_warnings():
              return int(m.succeed("journalctl -u nginx.service --no-pager | grep -c 'buffered to a temporary file' || true").strip())
          def post_big(path, marker, n, tok, cookie):
              m.succeed(f"""bash -c 'set -e; v={marker}$(head -c {n} /dev/zero | tr "\\0" A){marker}
                install -m 0600 /dev/null /root/body
                printf "token=%s&v0=%s&v0_confirm=%s" {tok} "$v" "$v" > /root/body'""")
              return m.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -H {shlex.quote('Cookie: ' + cookie)} -H 'Content-Type: application/x-www-form-urlencoded' --data-binary @/root/body {origin}{path}; rm /root/body").strip()
          # the check sees a spool (control location with default buffering)
          warned = nginx_warnings()
          post_big("/_test_spool", "control" + secrets.token_hex(8), 200000, "x", "x=y")
          m.wait_until_succeeds(f"test $(journalctl -u nginx.service --no-pager | grep -c 'buffered to a temporary file') -gt {warned}", timeout=30)
          warned = nginx_warnings()
          guest_root(m, "curl -sf -o /run/test-at http://127.0.0.1:${toString oidcPort}/mint")
          at = guest_root(m, "cat /run/test-at").strip()
          guest_root(m, "rm /run/test-at")
          rid8 = ask("testbox api token")
          code = post_big(f"/secret/{rid8}", value, 200000, token(rid8), f"hermes_session_at={at}")
          assert code == "200", code
          assert wait(rid8) == "set"
          assert guest(m, f"age -d -i ~/.config/age/identities {store}/clan-vars/per-machine/testbox/api/token/token.age | wc -c").strip() == str(200000 + 2 * len(value))
          rid9 = ask("testbox tls key")
          assert via_nginx(rid9, f"hermes_session_at={at}") == "200"
          html = m.succeed("cat /tmp/answer; rm /tmp/answer")
          assert "<textarea" in html and "-webkit-text-security" in html and "not verified" in html, html
          crlf = f"{value}-l1\r\n{value}-l2\r\n"
          body = urllib.parse.urlencode({"token": token(rid9), "v0": crlf, "v0_confirm": crlf})
          m.succeed(f"install -m 0600 /dev/null /root/body && printf %s '{body}' > /root/body")
          code = m.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -H {shlex.quote('Cookie: hermes_session_at=' + at)} -H 'Content-Type: application/x-www-form-urlencoded' --data-binary @/root/body {origin}/secret/{rid9}; rm /root/body").strip()
          assert code == "200", code
          assert wait(rid9) == "set"
          assert decrypt("testbox", "tls", "key") == f"{value}-l1\n{value}-l2\n"
          assert nginx_warnings() == warned, "nginx spooled a secret page's body"

          # the value nowhere but the store's ciphertext: no journal (any
          # field), no log (nginx's either), no request file, no state of
          # hermes, in the guest or on the host. Scanned from the host with
          # the value in a pattern file: a command line carrying it would
          # land in the journal itself (_CMDLINE).
          pattern = "/root/secret-prompt-pattern"
          m.succeed(f"install -m 0600 /dev/null {pattern} && printf '%s\\n' {value} > {pattern}")
          guest_leader = m.succeed("machinectl show infra-space -p Leader --value").strip()
          places = ["/var/lib/nixos-containers/infra-space", "/var/lib/infra-space/home",
                    f"/proc/{guest_leader}/root/run", f"/proc/{guest_leader}/root/tmp",
                    "/var/log", "/var/lib/nginx", "/var/cache/nginx", "/run", "/tmp", "/etc", "/root"]
          rc, out = m.execute(f"grep -rsF -l -f {pattern} --exclude=secret-prompt-pattern {' '.join(places)}")
          if rc == 0:
              _, entries = m.execute(f"journalctl -D /var/lib/nixos-containers/infra-space/var/log/journal -o verbose --no-pager | grep -F -B40 -f {pattern}")
              print(entries)
          assert rc != 0, out
          m.succeed(f"rm {pattern}")
    '';
}
