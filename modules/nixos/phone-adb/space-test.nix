# checks.phone-adb-space: ./default.nix with `space`, in the real containers: Roman's Agave, which gets the phone, and
# geninf-space, which does not. The phone is ./test-phone.py. Everything his agent does runs in a unit with the limits of
# upstream's agent sandbox. Covers: his agent approves the phone, asks for the status, moves bytes through the adb socket and
# runs plain adb; the sockets and the agent's adb server refuse other accounts of his space; the other space (its root too) has neither
# command nor socket; other accounts of the host reach none of it; all of it again after a restart of the daemon, of nginx, of the two
# sockets and of the container; the skill.
# The protocol, strangers and the infra agent's side: ./test.nix. What an Agave may be handed at all:
# ../spaces/agave/handed-test.nix.
{
  pkgs,
  inputs,
}:
let
  inherit (pkgs) lib;
  keys = ../spaces/test-keys;
  daemonTest = import ../spaces/test-daemon.nix { inherit pkgs; };
  secret = source: {
    inherit source;
    mode = "0400";
  };
  fake = name: secret (pkgs.writeText "fake" "test ${name}\n");
  certs =
    lib.genAttrs
      [
        "server"
        "phone"
      ]
      (
        name:
        pkgs.runCommand "tls-${name}" { nativeBuildInputs = [ pkgs.openssl ]; } ''
          mkdir $out
          openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 -subj /CN=${name} \
            -keyout $out/key.pem -out $out/cert.pem
        ''
      );
  anything =
    default:
    lib.mkOption {
      type = lib.types.anything;
      inherit default;
    };
in
pkgs.testers.runNixOSTest {
  name = "phone-adb-space";
  globalTimeout = 1500;
  node.specialArgs = { inherit inputs; };

  nodes.host =
    { nodes, ... }:
    {
      imports = [
        ../infra-space/test-clan-stub.nix
        ../spaces
        daemonTest.hostModule
        ./default.nix
      ];
      options = {
        clan.core.settings = {
          machine.name = lib.mkOption { default = "som"; };
          directory = lib.mkOption { default = "/nonexistent"; };
        };
        hyper.infraSpace = anything { };
        hyper.porkbunRecords.records = anything { };
        networking.publicIPv6 = anything {
          interface = "eth1";
          token = "::1";
        };
        services.hyperhermes.exposure = anything { publicIPv4 = "192.0.2.1"; };
        services.hyperhermes.androidApps.apps = anything { };
      };
      config = {
        virtualisation.memorySize = 6144;
        virtualisation.cores = 4;
        # the VM has a store of its own, which the containers share
        virtualisation.additionalPaths = [
          "${./test-phone.py}"
          "${./test-echo.py}"
          certs.phone
          certs.server
        ];
        networking.nftables.enable = true;
        networking.useNetworkd = true;
        services.nginx.enable = true;
        users.users.stranger.isNormalUser = true;
        environment.systemPackages = [ pkgs.python3 ];

        hyper.phoneAdb.instances.roman = {
          uid = 1245;
          host = "phone.example";
          space = {
            name = "agave-roman";
            user = "t-infra";
          };
        };

        hyper.spaces =
          lib.mapAttrs
            (
              _: more:
              {
                enable = true;
                address = nodes.host.networking.primaryIPv6Address;
                meshInterface = "eth1";
                adminKeys.dave = lib.trim (builtins.readFile (keys + "/admin.pub"));
              }
              // more
            )
            {
              agave-roman.guestModules = [
                {
                  services.agave.installerIso = lib.mkForce null;
                  environment.systemPackages = [ pkgs.python3 ];
                }
              ];
              geninf-space = {
                tpm = lib.mkForce false;
                usbPorts = lib.mkForce [ ];
              };
            };

        clan.core.vars.generators = {
          phone-adb-roman-tls.files = {
            "cert.pem" = {
              path = "${certs.server}/cert.pem";
              value = builtins.readFile "${certs.server}/cert.pem";
            };
            "key.pem".path = "${certs.server}/key.pem";
          };
          inference-api-key.files.token = { };
          teamclaude-api-key.files.key = { };
          openrouter-api-key.files.apikey = { };
        };
        environment.etc =
          lib.mapAttrs' (n: v: lib.nameValuePair "test-vars/${n}" v) {
            "space-agave-roman-hostkey/ssh_host_ed25519_key" = secret (keys + "/hostkey-agave-roman");
            "space-agave-roman-tenant-ssh/id_ed25519" = secret (keys + "/tenant-agave-roman");
            "space-agave-roman-key-nas/id_ed25519" = secret (keys + "/key-nas-agave-roman");
            "space-agave-roman-tenant-age/identity" = secret (
              pkgs.runCommand "test-tenant-age" {
                nativeBuildInputs = [ pkgs.age ];
              } "age-keygen -pq=false -o $out"
            );
            "space-geninf-space-hostkey/ssh_host_ed25519_key" = secret (keys + "/hostkey-geninf-space");
          }
          // lib.genAttrs' [
            "inference-api-key/token"
            "teamclaude-api-key/key"
            "openrouter-api-key/apikey"
            "space-agave-roman-teamclaude/key"
            "space-geninf-space-root-ssh/id_ed25519"
            "space-geninf-space-root-ssh-agave/id_ed25519"
            "space-geninf-space-git-geninf/id_ed25519"
            "space-geninf-space-git-clan-lol/id_ed25519"
            "space-geninf-space-zero-age/id_ed25519"
            "space-geninf-space-token-geninf/token"
            "space-geninf-space-token-clan-lol/token"
            "space-geninf-space-token-ci/token"
          ] (n: lib.nameValuePair "test-vars/${n}" (fake n));
      };
    };

  testScript = ''
    import json, shlex

    HOME = "/home/t-infra"
    his = "nixos-container run agave-roman -- "
    other = "nixos-container run geninf-space -- "
    SOCKETS = ("control/control.sock", "adb/adb.sock")
    ECHO = "python3 ${./test-echo.py} "
    SANDBOX = (
        "systemd-run -M agave-roman --quiet --collect --uid=t-infra --gid=t-infra"
        " -p MemoryMax=4G -p ProtectSystem=strict -p ProtectHome=tmpfs"
        f" -p BindPaths={HOME} -p InaccessiblePaths=-/var/lib/agave -p PrivateTmp=yes -p NoNewPrivileges=yes"
        f" --working-directory={HOME} -E HOME={HOME} -E PATH=/run/current-system/sw/bin"
    )

    def agent(cmd):
        """As the agent runs a command: upstream's transient unit, its limits."""
        return host.succeed(f"{SANDBOX} --pipe --wait /run/current-system/sw/bin/bash -c {shlex.quote(cmd)} 2>&1", timeout=120)

    def status():
        return json.loads(agent("phoneadb status"))

    def phone(mode):
        """As the app: it comes back by itself."""
        host.execute("systemctl stop phone")
        host.succeed(
            "systemd-run --collect --unit=phone -p Restart=always -p RestartSec=1 -p StartLimitIntervalSec=0 /run/current-system/sw/bin/python3"
            f" ${./test-phone.py} phone.example ${certs.phone} ${certs.server}/cert.pem {mode}")

    def connected():
        host.wait_until_succeeds(f"{SANDBOX} --pipe --wait /run/current-system/sw/bin/phoneadb status | grep -q '\"adb\": true'", timeout=90)

    def works():
        """Plain adb, from the agent to the phone and back."""
        connected()
        out = agent("phoneadb connect && phoneadb adb shell echo hi")
        assert "localfilesystem:/run/phone-adb/adb/adb.sock" in out and "ran shell:echo hi" in out, out

    def nobody_else():
        for user in ("nobody", "agave-roman", "agave"):
            as_user = f"{his}runuser -u {user} -- "
            # the account is there and can run something
            assert host.succeed(f"{as_user}/run/current-system/sw/bin/id -un").strip() == user
            # a home of its own, so that it is the socket that refuses
            out = host.fail(f"{as_user}/run/current-system/sw/bin/sh -c 'HOME=$(/run/current-system/sw/bin/mktemp -d) /run/current-system/sw/bin/phoneadb status' 2>&1")
            assert "no answer from the service at /run/phone-adb/control/control.sock" in out and "ermission denied" in out, (user, out)
            for s in SOCKETS:
                out = host.fail(f"{as_user}/run/current-system/sw/bin/{ECHO}/run/phone-adb/{s} 2>&1")
                assert "ermission denied" in out, (user, s, out)
        # the other space, its root included: no command, no socket, no directory of them
        for who in ("", "runuser -u geninf-space -- "):
            host.succeed(f"{other}{who}/run/current-system/sw/bin/true")
            for path in ("/run/current-system/sw/bin/phoneadb", "/run/phone-adb", "/run/space-sockets", "/run/phone-adb-roman"):
                host.succeed(f"{other}{who}/run/current-system/sw/bin/test ! -e {path}")
        # accounts of this host, by either way
        for user in ("stranger", "nginx"):
            for path in ("/run/phone-adb-roman/control/control.sock", "/run/phone-adb-roman/adb/adb.sock",
                         "/run/space-sockets/agave-roman/phone-adb-control", "/run/space-sockets/agave-roman/phone-adb"):
                out = host.fail(f"runuser -u {user} -- {ECHO}{path} 2>&1")
                assert "ermission denied" in out, (user, path, out)
            out = host.fail(f"runuser -u {user} -- phoneadb-roman status 2>&1")
            assert "ermission denied" in out, (user, out)

    host.wait_for_unit("phone-adb-roman.service")
    for name in ("agave-roman", "geninf-space"):
        host.wait_until_succeeds(f"nixos-container run {name} -- systemctl is-active multi-user.target", timeout=300)

    with subtest("his agent lets the phone in"):
        phone("echo")
        host.wait_until_succeeds("phoneadb-roman status | grep -q address", timeout=60)
        s = status()
        assert not s["connected"] and not s["approved"] and len(s["pending"]) == 1, s
        key = next(iter(s["pending"]))
        agent(f"phoneadb approve {key[:16]} phone")
        connected()
        assert list(status()["approved"]) == [key]

    with subtest("bytes through the adb socket"):
        agent(f"{ECHO}/run/phone-adb/adb/adb.sock")

    with subtest("plain adb; each command in a new sandbox, with the socket of the last adb server left behind"):
        phone("adbd")
        works()
        works()

    with subtest("nobody else, also while his agent uses the phone"):
        host.succeed(f"{SANDBOX} --unit=session /run/current-system/sw/bin/bash -c 'phoneadb disconnect; phoneadb adb kill-server; phoneadb connect && touch ~/session; sleep infinity'")
        server = f"{HOME}/.android/phoneadb/server.sock"
        host.wait_until_succeeds(f"{his}test -e {HOME}/session && {his}test -S {server}", timeout=60)
        assert "ran shell:id" in agent("phoneadb adb shell id")  # the session's adb server
        listening = host.succeed(f"{his}ss -Hltn")
        assert ":22 " in listening and ":5037 " not in listening, listening
        for user in ("nobody", "agave-roman", "agave"):
            out = host.fail(f"{his}runuser -u {user} -- /run/current-system/sw/bin/{ECHO}{server} 2>&1")
            assert "ermission denied" in out, (user, out)
        nobody_else()
        host.succeed(f"{his}systemctl stop session.service")

    with subtest("the daemon, nginx and the sockets restart"):
        for units in ("phone-adb-roman.service", "nginx.service", "space-socket-agave-roman-phone-adb.socket space-socket-agave-roman-phone-adb-control.socket"):
            host.succeed(f"systemctl restart {units}")
            works()
        nobody_else()

    with subtest("the container restarts"):
        host.succeed("systemctl restart container@agave-roman.service")
        host.wait_until_succeeds(f"{his}systemctl is-active multi-user.target", timeout=300)
        works()
        assert list(status()["approved"]) == [key]
        nobody_else()

    with subtest("the skill is there for his agent"):
        host.wait_until_succeeds(f"{his}systemctl is-active phone-adb-skill.service", timeout=60)
        assert "name: phone-adb" in agent("cat ~/.omp/agent/skills/phone-adb/SKILL.md")
  '';
}
