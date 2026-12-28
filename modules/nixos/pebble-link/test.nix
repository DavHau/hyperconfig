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
# And two instances on one host (dave, roman): a phone approved at one is a
# stranger at the other, each server has a key of its own, neither user reads
# the other's state, sockets or token, each release service signs its own app
# only, a preset of one does not exist for the other. How roman's socket gets
# into his container: ../spaces/test.nix.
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
      person ? "",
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
        pname = "pebble-link${person}";
        version = "1-${toString code}";
        passthru = {
          apk = "pebble-link${person}-1-${toString code}-unsigned.apk";
          versionCode = code;
          stamp = stamp // {
            inherit host;
          };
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
        printf %s "$config" | bash ${./stamp-apk.sh} app.apk $out/pebble-link${person}-1-${toString code}-unsigned.apk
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
    roman = app {
      code = 3;
      host = "watch-roman.test";
      person = "-roman";
    };
  };
  repo = pkgs.runCommand "repo" { } ''
    mkdir -p $out/apps
    ${lib.concatMapStrings (n: "cp -r ${apps.${n}} $out/apps/${n}\n") (lib.attrNames apps)}
    cp ${pkgs.pkgsStatic.busybox}/bin/busybox $out/busybox
    cp ${pkgs.writeText "flake.nix" ''
      {
        outputs = { self }: {
          nixosConfigurations.som.config.services.hyperhermes.androidApps.apps = builtins.mapAttrs (_: src: derivation {
            name = "pebble-link-stamped";
            system = "x86_64-linux";
            builder = "''${self}/busybox";
            args = [ "sh" "-c" "$builder mkdir $out && $builder cp $src/* $out/" ];
            inherit src;
          }) {
            pebble-link = "''${self}/apps/''${builtins.readFile "''${self}/which"}";
            pebble-link-roman = "''${self}/apps/roman";
          };
        };
      }
    ''} $out/flake.nix
  '';
  password = "test-store-pass";
  presetApp = pkgs.runCommand "app.pbw" { nativeBuildInputs = [ pkgs.python3 ]; } ''
    python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1], "w").writestr("pebble-js-app.js", "\"@WATCH_PRESET@\"")' $out
  '';
  tlsFor =
    name:
    pkgs.runCommand "tls-${name}" { nativeBuildInputs = [ pkgs.openssl ]; } ''
      mkdir $out
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 36500 \
        -subj /CN=pebble-link -keyout $out/key.pem -out $out/cert.pem
    '';
  tls = tlsFor "dave";
  tlsRoman = tlsFor "roman";
  # A phone: only its key counts.
  phone = tlsFor "phone";
  # Another app, signed after pebble-link; without /run/zz.apk that fails.
  zz = pkgs.runCommand "zz" {
    pname = "zz";
    version = "1";
    passthru.apk = "zz.apk";
  } "mkdir $out && ln -s /run/zz.apk $out/zz.apk";
in
pkgs.testers.runNixOSTest {
  name = "pebble-release";

  node.specialArgs.inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.pebble-link-apk =
    unstamped;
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
        hyper.spaces = lib.mkOption { type = lib.types.anything; };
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
        clan.core.vars.generators.pebble-link-roman-tls.files = {
          "cert.pem".path = "${tlsRoman}/cert.pem";
          "key.pem".path = "${tlsRoman}/key.pem";
        };
        # The app's build tree, 1.2 GiB.
        system.extraDependencies = lib.mkForce [ ];
        hyper.pebbleLink.instances.dave = {
          id = "pebble-link";
          uid = 1239;
          inherit (stamp) host;
          release.signer = lib.fileContents ./release/test-key.sha256;
          # What roman must not get
          voiceSocket = "/run/test-voice.sock";
          pointer.socket = "/run/test-pointer.sock";
          pointer.token = "/run/test-secrets/pointer";
          adb.key = "/run/test-secrets/adbkey";
          adb.networks = [ "192.0.2.0/24" ];
          # Without its token file the daemon starts all the same.
          presets.home = {
            url = "https://home.test";
            tokenFile = "/run/test-secrets/missing";
            pbw = "${presetApp}";
          };
        };
        hyper.pebbleLink.instances.roman = {
          uid = 1243;
          host = "watch-roman.test";
          space = {
            name = "his";
            user = "t-infra";
          };
          release.signer = lib.fileContents ./release/test-key.sha256;
          presets.his = {
            url = "https://his.test";
            tokenFile = "/run/test-secrets/his";
            pbw = null;
          };
        };
        # Switches here are the test's own.
        system.preSwitchChecks.fleet-deploy-guard = lib.mkForce "";
        hyper.fleetDeployGuard.remote = "git://127.0.0.1/repo";
        services.hyperhermes.androidApps = {
          enable = true;
          host = "apps.test";
          apps.pebble-link = lib.mkForce apps.v3;
          apps.pebble-link-roman = lib.mkForce apps.roman;
          apps.zz = zz;
          keystoreFile = "/run/test-secrets/keystore.p12";
          passwordFile = "/run/test-secrets/password";
        };
        systemd.tmpfiles.rules = [
          "C /run/zz.apk 0444 root root - ${apps.v2}/${apps.v2.apk}"
          "d /run/test-secrets 0700 root root -"
          "C /run/test-secrets/keystore.p12 0400 root root - ${./release/test-key.p12}"
          "f /run/test-secrets/password 0400 root root - ${password}"
          "f /run/test-secrets/his 0400 root root - his.to.ken"
          "f /run/test-secrets/pointer 0400 root root - pointer.to.ken"
          "f /run/test-secrets/adbkey 0400 root root - none"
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
        specialisation.older.configuration.services.hyperhermes.androidApps.apps.pebble-link =
          lib.mkOverride 40 apps.v2;
        specialisation.newer.configuration.services.hyperhermes.androidApps.apps.pebble-link =
          lib.mkOverride 40 apps.v5;
        # A deploy that changes the daemon: its activation lasts until /run/go
        # is there, then the daemon is slow to listen.
        specialisation.link.configuration = {
          system.activationScripts.hold = "touch /run/held; until [ -e /run/go ]; do ${pkgs.coreutils}/bin/sleep 0.2; done";
          systemd.services.pebble-link.serviceConfig.ExecStart = lib.mkForce (
            pkgs.writeShellScript "slow-linkd" ''
              ${pkgs.coreutils}/bin/sleep 10
              exec ${
                # %d is systemd's
                lib.replaceStrings [ "%d" ] [ "$CREDENTIALS_DIRECTORY" ]
                  config.systemd.services.pebble-link.serviceConfig.ExecStart
              }
            ''
          );
        };
        nix.settings = {
          substituters = lib.mkForce [ ];
        };
        environment.systemPackages = [
          pkgs.git
          pkgs.apksigner
          pkgs.openssl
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
    import shlex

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

    CTL = {"dave": "/run/pebble-link/control/control.sock", "roman": "/run/pebble-link-roman/control/control.sock"}
    HOST = {"dave": "watch.test", "roman": "watch-roman.test"}

    def control(who, path, *more):
        return json.loads(som.succeed(f"curl -sf --unix-socket {CTL[who]} {' '.join(more)} http://x{path}"))

    def knock(who, what=f"blob/{'0' * 32}"):
        """The phone at that person's address: 403, or what an approved key gets for something that is not there."""
        return som.succeed(
            f"curl -sk -o /dev/null -w '%{{http_code}}' --resolve {HOST[who]}:443:127.0.0.1"
            f" --cert ${phone}/cert.pem --key ${phone}/key.pem https://{HOST[who]}/v1/{what}"
        ).strip()

    with subtest("two people: a phone of one is a stranger to the other"):
        som.wait_for_unit("pebble-link-roman.service")
        som.wait_for_unit("nginx.service")
        assert (knock("dave"), knock("roman")) == ("403", "403")
        (key,) = control("roman", "/devices")["pending"]
        control("roman", "/approve", "-d", f"'{json.dumps({'key': key, 'name': 'his'})}'")
        assert (knock("dave"), knock("roman")) == ("403", "404")
        assert list(control("roman", "/devices")["approved"]) == [key]
        assert control("dave", "/devices")["approved"] == {}

    with subtest("two people: voice, TV pointer and adb of one are not there for the other"):
        def handed(id):
            return som.succeed(f"systemctl cat {id}.service")
        marks = ("--voice-socket", "--pointer-", "pointer-token", "--adb-socket")
        assert all(m in handed("pebble-link") for m in marks), handed("pebble-link")
        assert not any(m in handed("pebble-link-roman") for m in marks), handed("pebble-link-roman")
        assert som.succeed("ls /run/credentials/pebble-link-roman.service").split() == ["preset-his"]
        som.succeed("systemctl cat pebble-link-adb.socket", "command -v pebble-link-adb-pair")
        som.fail("systemctl cat pebble-link-roman-adb.socket")
        som.fail("command -v pebble-link-roman-adb-pair")
        # his approved phone asks for them
        for name in ("voice", "pointer"):
            assert knock("roman", name) == "404", name

    with subtest("two people: each server shows its own certificate"):
        for who, cert in (("dave", "${tls}/cert.pem"), ("roman", "${tlsRoman}/cert.pem")):
            shown = som.succeed(f"openssl s_client -connect 127.0.0.1:443 -servername {HOST[who]} </dev/null 2>/dev/null | openssl x509")
            assert shown.strip() == som.succeed(f"cat {cert}").strip(), who

    with subtest("one IPv6 network is one client, whatever address it takes"):
        som.succeed("for i in $(seq 1 90); do ip -6 addr add fd77::$i/64 dev lo nodad; done")
        codes = som.succeed(
            "seq 1 90 | xargs -P 30 -I{} curl -sk -o /dev/null -w '%{http_code}\\n' --interface fd77::{}"
            " --cert ${phone}/cert.pem --key ${phone}/key.pem"
            f" --resolve '{HOST['roman']}:443:[fd77::1]' https://{HOST['roman']}/v1/blob/{'0' * 32} || true"
        ).split()
        assert len(codes) == 90 and set(codes) == {"404", "503"}, codes

    with subtest("two people: nobody opens the other's socket, state or token"):
        both = {"dave": ("pebble-link", "pebble-release"), "roman": ("pebble-link-roman", "pebble-release-roman")}
        for me, other in (("dave", "roman"), ("roman", "dave")):
            user, (link, release_id) = both[me][0], both[other]
            for path in (CTL[other], f"/run/{link}/phone/phone.sock"):
                som.fail(f"runuser -u {user} -- curl -s --max-time 5 --unix-socket {path} http://x/devices")
            som.fail(f"runuser -u {user} -- ls /var/lib/{link}")
            som.fail(f"runuser -u {user} -- ls /run/credentials/{link}.service")
            som.fail(f"runuser -u {user} -- python3 -c 'import socket; socket.socket(socket.AF_UNIX).connect(\"/run/{release_id}/release.sock\")'")
            som.succeed(f"runuser -u {user} -- curl -sf --unix-socket {CTL[me]} http://x/devices")
        # the infra agent releases dave's app, not roman's
        som.fail("runuser -u infra -- python3 -c 'import socket; socket.socket(socket.AF_UNIX).connect(\"/run/pebble-release-roman/release.sock\")'")

    with subtest("two people: presets and private rows of one do not exist for the other"):
        answer = lambda who, name: som.succeed(
            f"curl -s --unix-socket {CTL[who]} --data-binary @${presetApp} 'http://x/preset/{name}?hash'"
        )
        assert '"sha256"' in answer("roman", "his"), answer("roman", "his")
        assert "no preset his" in answer("dave", "his") and "no preset home" in answer("roman", "home")
        control("roman", "/private", "-X", "PUT", "-d", "'{\"health\": {\"heightMm\": 1}}'")
        assert control("dave", "/private") == {}
        assert "his.to.ken" not in som.succeed("journalctl -o cat; cat /var/lib/pebble-link-roman/*.json")

    with subtest("two people: root's pebblectl for roman's watch has a name of its own"):
        assert list(json.loads(som.succeed("pebblectl-roman devices"))["approved"]) == [key]
        assert json.loads(som.succeed("pebblectl devices"))["approved"] == {}
        # Each daemon answers at once for a phone that is away, with its own last status only
        som.succeed("""echo '{"time": 1, "mark": "his"}' > /var/lib/pebble-link-roman/last-status.json""")
        code, out = som.execute("timeout 5 pebblectl-roman status 2>/dev/null")
        away = json.loads(out)
        assert (code, away["connected"], away["linkOpen"], away["lastStatus"]["mark"]) == (1, False, False, "his"), (code, out)
        assert json.loads(som.succeed("pebblectl devices"))["lastStatus"] is None
        assert "no phone approved yet" in som.fail("timeout 5 pebblectl status 2>&1")
        # What was applied last is his word: root opens no file it names
        secret = {"applied": {"apps": {"x": {"pbw": "/run/test-secrets/password", "uuid": "u"}}}}
        som.succeed(f"echo {shlex.quote(json.dumps(secret))} > /tmp/d", f"curl -sf --unix-socket {CTL['roman']} -X PUT -d @/tmp/d http://x/declared")
        assert "runs in the space his" in som.fail("pebblectl-roman reapply 2>&1")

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

    with subtest("each release service signs its own app only"):
        out = json.loads(som.succeed(
            "runuser -u pebble-link-roman -- env PEBBLE_RELEASE_SOCKET=/run/pebble-release-roman/release.sock"
            " python3 ${./server}/pebblectl.py release-app --sign-only --output /dev/null"
        ))
        assert (out["file"], out["versionCode"]) == ("pebble-link-roman-1-3.apk", 3), out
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

    with subtest("a client that calls without end leaves few lines, and the daemons have a limit"):
        som.succeed(f"curl -s -o /dev/null --unix-socket {CTL['roman']} -d '{json.dumps({'cmd': 'status', 'wait': 0})}' 'http://x/call?[1-1000]'")
        som.succeed("journalctl --sync")
        lines = int(som.succeed("journalctl -u pebble-link-roman -o cat | grep -c '^call status'"))
        assert 0 < lines < 500, lines
        for unit in ("pebble-link", "pebble-link-roman"):
            assert som.succeed(f"systemctl show -P LogRateLimitBurst {unit}").strip() == "200", unit

    with subtest("the steps ran without the key, and nothing logged it"):
        som.fail("journalctl | grep -v 'grep' | grep -F ${password}")
        som.fail("grep -rlF ${password} /var/lib/android-apps /var/lib/private /var/cache/private")
        print(som.succeed("journalctl -o cat -t python3 | grep seconds"))
  '';
}
