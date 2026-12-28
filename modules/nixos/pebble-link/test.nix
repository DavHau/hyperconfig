# ./release.nix with the real signing module, a throwaway key and a git server
# in place of GitHub (VM: the steps are real units with users of their own).
# The "app" is a manifest and a stamp; the repository's flake picks one of
# several by the file `which`. Covers: a commit of main is built and signed with
# the bytes a deploy gives; malformed input, a commit that is not on main, a
# lower versionCode, the same versionCode with other contents, another
# applicationId or server are refused and change nothing; other users get
# nothing; a deploy of an older app keeps the newer one, a newer one wins.
# Also ./default.nix's units, without a phone: a switch leaves pebble-link
# running until it restarts it; pebble-link-reapply meanwhile, while pebble-link
# is stopped, while it starts, and when it is stopped under a run; a broken
# daemon and a failing run still end as failed units.
# unstamped: packages.pebble-link-apk, for its Android SDK.
{ pkgs, unstamped }:
let
  inherit (pkgs) lib;
  stamp = {
    host = "watch.test";
    port = 443;
    certificates = [ "test" ];
  };
  manifest =
    id:
    pkgs.writeText "AndroidManifest.xml" ''
      <manifest xmlns:android="http://schemas.android.com/apk/res/android" package="${id}"><application/></manifest>
    '';
  app =
    {
      code,
      id ? "com.davhau.pebblelink",
      host ? stamp.host,
      extra ? "",
      broken ? false,
    }:
    pkgs.runCommand "pebble-link-stamped"
      {
        nativeBuildInputs = [
          pkgs.zip
          pkgs.python3
        ];
        config = builtins.toJSON (stamp // { inherit host; });
        pname = "pebble-link";
        version = "1-${toString code}";
        passthru = {
          apk = "pebble-link-1-${toString code}-unsigned.apk";
          versionCode = code;
          inherit stamp;
        };
      }
      ''
        sdk=${unstamped.ANDROID_HOME}
        mkdir $out
        $sdk/build-tools/37.0.0/aapt2 link --manifest ${manifest id} -I $sdk/platforms/android-36/android.jar \
          --version-code ${toString code} --version-name 1-${toString code} --min-sdk-version 26 -o app.apk
        ${lib.optionalString (extra != "") ''
          mkdir assets && echo ${extra} > assets/extra && touch -d @315532800 assets/extra && zip -q -X app.apk assets/extra
        ''}
        export PATH=$PATH:${unstamped.buildTools}
        printf %s "$config" | bash ${./stamp-apk.sh} app.apk $out/pebble-link-1-${toString code}-unsigned.apk
        ${lib.optionalString broken ''
          python3 ${pkgs.writeText "damage.py" ''
            import sys, zipfile
            i = zipfile.ZipFile(sys.argv[1]).getinfo("assets/extra")
            with open(sys.argv[1], "r+b") as f:
                f.seek(i.header_offset + 26)
                name, more = int.from_bytes(f.read(2), "little"), int.from_bytes(f.read(2), "little")
                f.seek(i.header_offset + 30 + name + more)
                f.write(b"\xff" * i.compress_size)
          ''} $out/*.apk
        ''}
      '';
  apps = {
    v2 = app { code = 2; };
    v3 = app { code = 3; };
    v4 = app { code = 4; };
    v4other = app {
      code = 4;
      extra = "changed";
    };
    v5 = app { code = 5; };
    v6 = app { code = 6; };
    broken = app {
      code = 7;
      extra = lib.concatStrings (lib.genList (_: "damaged") 50);
      broken = true;
    };
    otherid = app {
      code = 9;
      id = "com.example.other";
    };
    otherhost = app {
      code = 9;
      host = "evil.test";
    };
    unmerged = app { code = 9; };
  };
  repo = pkgs.runCommand "repo" { } ''
    mkdir -p $out/apps
    ${lib.concatMapStrings (n: "cp -r ${apps.${n}} $out/apps/${n}\n") (lib.attrNames apps)}
    cp ${pkgs.pkgsStatic.busybox}/bin/busybox $out/busybox
    cp ${pkgs.writeText "flake.nix" ''
      {
        outputs = { self }: {
          nixosConfigurations.som.config.services.hyperhermes.androidApps.apps.pebble-link = derivation {
            name = "pebble-link-stamped";
            system = "x86_64-linux";
            builder = "''${self}/busybox";
            args = [ "sh" "-c" "$builder mkdir $out && $builder cp $src/* $out/" ];
            src = "''${self}/apps/''${builtins.readFile "''${self}/which"}";
          };
        };
      }
    ''} $out/flake.nix
  '';
  password = "test-store-pass";
  presetApp = pkgs.runCommand "app.pbw" { nativeBuildInputs = [ pkgs.python3 ]; } ''
    python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1], "w").writestr("pebble-js-app.js", "\"@WATCH_PRESET@\"")' $out
  '';
  tls = pkgs.runCommand "tls" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 36500 \
      -subj /CN=pebble-link -keyout $out/key.pem -out $out/cert.pem
  '';
  # Another app, signed after pebble-link; without /run/zz.apk that fails.
  zz =
    pkgs.runCommand "zz" {
      pname = "zz";
      version = "1";
      passthru.apk = "zz.apk";
    } "mkdir $out && ln -s /run/zz.apk $out/zz.apk";
in
pkgs.testers.runNixOSTest {
  name = "pebble-release";

  node.specialArgs.inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.pebble-link-apk = unstamped;
  nodes.som =
    { config, lib, ... }:
    {
      imports = [
        ./default.nix
        ../fleet-deploy-guard
        ../infra-space/test-clan-stub.nix
        ../../../hyperhermes/modules/android-apps.nix
      ];
      # Stand-ins for what ./default.nix sets or reads elsewhere.
      options = {
        hyper.infraSpace.agentTools.sockets = lib.mkOption { type = lib.types.anything; };
        hyper.porkbunRecords.records = lib.mkOption { type = lib.types.anything; };
        networking.publicIPv6 = lib.mkOption {
          default = {
            interface = "eth0";
            token = "::1";
          };
        };
        services.hyperhermes.exposure.publicIPv4 = lib.mkOption { default = "192.0.2.1"; };
      };
      config = {
        clan.core.vars.generators.pebble-link-tls.files = {
          "cert.pem".path = "${tls}/cert.pem";
          "key.pem".path = "${tls}/key.pem";
        };
        # The app's build tree, 1.2 GiB.
        system.extraDependencies = lib.mkForce [ ];
        hyper.pebbleLink = {
          enable = true;
          inherit (stamp) host;
          release.signer = lib.fileContents ./release/test-key.sha256;
          # Without its token file the daemon starts all the same.
          presets.home = {
            url = "https://home.test";
            tokenFile = "/run/test-secrets/missing";
            pbw = "${presetApp}";
          };
        };
        # Switches here are the test's own.
        system.preSwitchChecks.fleet-deploy-guard = lib.mkForce "";
        hyper.fleetDeployGuard.remote = "git://127.0.0.1/repo";
        services.hyperhermes.androidApps = {
          enable = true;
          host = "apps.test";
          apps.pebble-link = lib.mkForce apps.v3;
          apps.zz = zz;
          keystoreFile = "/run/test-secrets/keystore.p12";
          passwordFile = "/run/test-secrets/password";
        };
        systemd.tmpfiles.rules = [
          "C /run/zz.apk 0444 root root - ${apps.v2}/${apps.v2.apk}"
          "d /run/test-secrets 0700 root root -"
          "C /run/test-secrets/keystore.p12 0400 root root - ${./release/test-key.p12}"
          "f /run/test-secrets/password 0400 root root - ${password}"
        ];
        services.nginx = {
          enable = true;
          virtualHosts."apps.test".default = true;
        };
        users.users = {
          infra = {
            isSystemUser = true;
            group = "infra";
          };
          other = {
            isSystemUser = true;
            group = "infra";
          };
        };
        users.groups.infra = { };
        systemd.services.git-daemon = {
          wantedBy = [ "multi-user.target" ];
          path = [ pkgs.git ];
          serviceConfig.ExecStart = "${pkgs.git}/bin/git daemon --reuseaddr --export-all --base-path=/srv /srv";
          serviceConfig.ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p /srv";
        };
        specialisation.older.configuration.services.hyperhermes.androidApps.apps.pebble-link = lib.mkOverride 40 apps.v2;
        specialisation.newer.configuration.services.hyperhermes.androidApps.apps.pebble-link = lib.mkOverride 40 apps.v5;
        # A deploy that changes the daemon: its activation lasts until /run/go
        # is there, then the daemon is slow to listen.
        specialisation.link.configuration = {
          system.activationScripts.hold = "touch /run/held; until [ -e /run/go ]; do ${pkgs.coreutils}/bin/sleep 0.2; done";
          systemd.services.pebble-link.serviceConfig.ExecStart = lib.mkForce (
            pkgs.writeShellScript "slow-linkd" ''
              ${pkgs.coreutils}/bin/sleep 10
              exec ${config.systemd.services.pebble-link.serviceConfig.ExecStart}
            ''
          );
        };
        nix.settings = {
          substituters = lib.mkForce [ ];
        };
        environment.systemPackages = [
          pkgs.git
          pkgs.apksigner
          pkgs.python3
        ];
        virtualisation = {
          memorySize = 3072;
          diskSize = 4096;
          cores = 4;
        };
      };
    };

  testScript = ''
    import json

    signed = "/var/lib/android-apps"
    ctl = "runuser -u infra -- python3 ${./server}/pebblectl.py release-app --sign-only"

    som.wait_for_unit("android-apps-sign.service")
    som.wait_for_unit("pebble-release.socket")
    som.wait_for_unit("git-daemon.service")

    # The token's file is missing: the daemon runs, only this app is refused.
    som.wait_for_unit("pebble-link.service")
    out = som.succeed("curl -s --unix-socket /run/pebble-link/control/control.sock -X POST http://x/preset/home")
    assert "no long-lived access token" in out, out

    som.succeed(
        "git config --system user.email t@t", "git config --system user.name t",
        "cp -r ${repo} /root/work", "chmod -R u+w /root/work",
        "git -C /root/work init -q -b main", "git init -q --bare -b main /srv/repo",
        "git -C /root/work remote add origin /srv/repo",
    )

    def commit(which, branch="main"):
        som.succeed(
            f"cd /root/work && printf %s {which} > which && git add -A && git commit -qm {which}"
            f" && git push -q origin HEAD:refs/heads/{branch}"
        )
        return som.succeed("git -C /root/work rev-parse HEAD").strip()

    def state():
        return som.succeed(f"cd {signed} && sha256sum *; ls -l /nix/var/nix/gcroots/android-apps/pebble-link | sed 1d")

    def release(rev=""):
        out = json.loads(som.succeed(f"{ctl} {rev} --output /dev/null"))
        som.succeed(f"echo '{out['sha256']}  {signed}/{out['file']}' | sha256sum -c")
        return out

    def refused(rev, why):
        before = state()
        _, out = som.execute(f"{ctl} {rev} 2>&1")
        assert "not released" in out and why in out, out
        assert state() == before, state()

    first = state()
    assert "pebble-link-1-3.apk" in first and "/3 ->" in first.replace(" 3 ->", " /3 ->"), first

    with subtest("the app of a deploy, released again, is the same signed file"):
        v3 = commit("v3")
        r = release()
        assert (r["commit"], r["versionCode"]) == (v3, 3), r
        assert state() == first, state()

    with subtest("a newer commit of main, by id"):
        v4 = commit("v4")
        r = release(v4)
        print(r)
        assert (r["commit"], r["versionCode"], r["file"]) == (v4, 4, "pebble-link-1-4.apk"), r
        som.succeed(f"apksigner verify --print-certs {signed}/pebble-link-1-4.apk | grep -q ${lib.fileContents ./release/test-key.sha256}")
        som.succeed(f"grep -q pebble-link-1-4.apk {signed}/index.html")
        som.fail(f"test -e {signed}/pebble-link-1-3.apk")

    with subtest("malformed requests"):
        before = state()
        som.succeed("rm -rf /var/lib/private/pebble-release-main/main.git")
        for bad in ["main", "HEAD", v4[:12], v4.upper(), v4 + "0", "--help", "x/../y", "/nix/store/x", "git://127.0.0.1/repo?rev=" + v4, "$(id)"]:
            out = som.succeed(
                "runuser -u infra -- python3 -c 'import socket, sys; s = socket.socket(socket.AF_UNIX);"
                f" s.connect(\"/run/pebble-release/release.sock\"); s.sendall(sys.argv[1].encode() + b\"\\n\");"
                f" print(s.makefile().read())' '{bad}'"
            )
            assert json.loads(out)["error"].startswith("not a full commit id"), out
        som.fail("test -e /var/lib/private/pebble-release-main/main.git")
        assert state() == before, state()

    with subtest("a commit that is not on main"):
        rev = commit("unmerged", "side")
        refused(rev, "is not on main")
        refused("0" * 40, "is not on main")
        som.succeed("git -C /root/work reset -q --hard HEAD~1")

    with subtest("an older versionCode, whether by an old commit or a new one"):
        refused(v3, "is older than the released 4")
        refused(commit("v2"), "is older than the released 4")

    with subtest("the same versionCode with other contents"):
        refused(commit("v4other"), "already released with other contents")

    with subtest("another app, another server"):
        refused(commit("otherid"), "com.example.other")
        refused(commit("otherhost"), "another server address")

    with subtest("an app that cannot be signed"):
        refused(commit("broken"), "could not sign it")
        som.succeed("systemctl is-active android-apps-sign", "journalctl -u android-apps-sign | grep -q 'cannot sign versionCode 7'")

    with subtest("a signing fault does not bring an older app back"):
        before = state()
        som.succeed("mv /run/test-secrets/password /run/test-secrets/p", "echo wrong > /run/test-secrets/password")
        som.fail("systemctl restart android-apps-sign")
        assert state() == before, state()
        som.succeed("mv /run/test-secrets/p /run/test-secrets/password", "systemctl restart android-apps-sign")
        assert state() == before, state()

    with subtest("two faults in a row do not bring an older app back"):
        before = state()
        som.succeed("mv /run/zz.apk /run/zz")
        _, out = som.execute(f"{ctl} {commit('v6')} 2>&1")
        assert "sign failed" in out, out
        som.succeed("mv /run/test-secrets/password /run/test-secrets/p", "echo wrong > /run/test-secrets/password")
        som.fail("systemctl restart android-apps-sign")
        som.succeed("mv /run/test-secrets/p /run/test-secrets/password", "mv /run/zz /run/zz.apk", "systemctl restart android-apps-sign")
        assert state() == before, state()

    with subtest("many signing runs in a row"):
        som.succeed("for i in 1 2 3 4 5 6 7 8; do systemctl restart android-apps-sign || exit 1; done")
        assert state() == before, state()

    with subtest("nobody else"):
        out = som.fail("runuser -u other -- python3 ${./server}/pebblectl.py release-app --sign-only 2>&1")
        assert "Permission denied" in out, out
        som.fail("runuser -u infra -- cat /run/test-secrets/password")

        som.fail("runuser -u other -- test -r /run/pebble-release/lock")
        som.succeed("test -z \"$(systemctl --failed --no-legend 'pebble-release@*')\"")

    with subtest("a deploy with an older app keeps the newer one"):
        before = state()
        som.succeed("/run/current-system/specialisation/older/bin/switch-to-configuration test >&2")
        som.succeed("journalctl -u android-apps-sign | grep -q 'keeping versionCode 4'")
        assert state() == before, state()

    with subtest("a deploy with a newer app replaces it, and it stays"):
        som.succeed("/run/booted-system/specialisation/newer/bin/switch-to-configuration test >&2")
        now = state()
        assert "pebble-link-1-5.apk" in now and "pebble-link-1-4.apk" not in now, now
        refused(v4, "is older than the released 5")
        assert release(commit("v5"))["versionCode"] == 5
        assert state() == now, state()

    def state_of(unit):
        return som.succeed(f"systemctl show -P ActiveState {unit}.service").strip()

    def reapply():
        """As the timer starts it: the state it leaves counts, not systemctl's answer."""
        som.execute("systemctl start pebble-link-reapply.service")
        return state_of("pebble-link-reapply")

    def looked():
        """Runs that reached the daemon, which has no phone here."""
        return int(som.succeed("journalctl --sync; journalctl -u pebble-link-reapply -o cat | grep -c 'the phone is not connected' || true"))

    with subtest("reapply without a phone"):
        som.succeed("systemctl stop pebble-link-reapply.timer")
        som.wait_for_file("/run/pebble-link/control/control.sock")
        before = looked()
        assert reapply() == "inactive"
        assert looked() == before + 1

    with subtest("reapply while the daemon is stopped"):
        som.succeed("systemctl stop pebble-link")
        assert reapply() == "inactive", som.succeed("journalctl -u pebble-link-reapply -n 20")
        assert state_of("pebble-link") == "inactive", "reapply started the daemon"
        assert looked() == before + 1
        som.succeed("systemctl start pebble-link")

    with subtest("the daemon runs while a deploy activates"):
        old = som.succeed("systemctl show -P MainPID pebble-link")
        som.succeed(
            "systemd-run --unit=deploy --service-type=exec -p RemainAfterExit=yes"
            " /run/booted-system/specialisation/link/bin/switch-to-configuration test"
        )
        som.wait_for_file("/run/held", 60)
        assert som.succeed("systemctl show -P MainPID pebble-link") == old, "the deploy stopped the daemon before its activation"
        assert reapply() == "inactive", som.succeed("journalctl -u pebble-link-reapply -n 20")
        assert looked() == before + 2

    with subtest("reapply while the daemon starts and does not listen yet"):
        som.succeed("touch /run/go")
        som.wait_until_succeeds("pgrep -f '[s]low-linkd'", 120)
        assert reapply() == "inactive", som.succeed("journalctl -u pebble-link-reapply -n 20")
        assert looked() == before + 3
        som.wait_until_succeeds("systemctl show -P SubState deploy | grep -qx exited", 120)
        # The switch started it again.
        som.succeed("systemctl stop pebble-link-reapply.timer")

    with subtest("the daemon is stopped under a running reapply"):
        som.succeed("systemctl kill -s STOP pebble-link", "systemctl start --no-block pebble-link-reapply")
        som.wait_until_succeeds("pgrep -f '[p]ebblectl.py reapply'", 30)
        som.succeed("systemctl stop pebble-link")
        assert state_of("pebble-link-reapply") == "inactive"
        som.succeed("systemctl start pebble-link")
        assert reapply() == "inactive"
        assert looked() == before + 4

    with subtest("a reapply that fails by itself is a failed unit"):
        som.succeed("rm /run/pebble-link/control/control.sock")
        assert reapply() == "failed"
        som.succeed("systemctl reset-failed pebble-link-reapply", "systemctl restart pebble-link")
        assert reapply() == "inactive"

    with subtest("a daemon that is broken for good is a failed unit"):
        som.succeed(
            "mkdir -p /run/systemd/system/pebble-link.service.d",
            "printf '[Service]\\nRestartMaxDelaySec=3\\nExecStart=\\nExecStart=${pkgs.coreutils}/bin/false\\n'"
            " > /run/systemd/system/pebble-link.service.d/broken.conf",
            "systemctl daemon-reload",
        )
        som.execute("systemctl restart pebble-link")
        som.wait_until_succeeds("systemctl is-failed pebble-link", 180)
        assert reapply() == "inactive"

    with subtest("the steps ran without the key, and nothing logged it"):
        som.fail("journalctl | grep -v 'grep' | grep -F ${password}")
        som.fail("grep -rlF ${password} /var/lib/android-apps /var/lib/private /var/cache/private")
        print(som.succeed("journalctl -o cat -t python3 | grep seconds"))
  '';
}
