# The part of checks.spaces (../test.nix) about an Agave instance without
# the fleet role, beside the one that has it: python for its testScript,
# after the subtest that found agave-fleet serving. The instance's own keys
# only, off until the import, the import itself on synthetic state (the
# other instance's export, with keys of the old place planted in it), and a
# rotated tenant key.
{
  pub,
  nc,
  hosts,
}:
''
  def runit(unit, prop):
      return space_root("agave-roman", f"systemctl show -p {prop} --value {unit}").strip()

  with subtest("agave-roman: beside agave-fleet with nothing of this fleet's, off until its state is imported"):
      name, other = "agave-roman", "agave-fleet"
      g, o = spaces[name]["v4"], spaces[other]["v4"]
      # every credential its root holds: its own keys, the inference token, the host key
      got = set(space_root(name, "ls /run/credentials/@system").split())
      assert got == {"teamclaude-key", "tenant-ssh", "tenant-age", "key-nas", "inference-token", "ssh-host-key"}, got
      # none of the other instance's, by content, anywhere in it
      for var in (
          "space-agave-fleet-tenant-ssh/id_ed25519",
          "space-agave-fleet-tenant-age/identity",
          "space-agave-fleet-teamclaude/key",
          "space-agave-fleet-hostkey/ssh_host_ed25519_key",
          "infra-space-secrets-github/id_ed25519",
      ):
          lines = [l for l in host.succeed(f"cat /etc/test-vars/{var}").splitlines() if l and not l.startswith(("-----", "#"))]
          line = lines[len(lines) // 2]
          needle = "[" + line[0] + "]" + re.escape(line[1:])
          _, hits = host.execute(f"nixos-container run {name} -- grep -rlE {shlex.quote(needle)} /run /etc /home /var /root 2>/dev/null")
          assert hits.strip() == "", (var, hits)
      # nor the fleet role's tools: upstream's own clan and deploy
      tools = space_root(name, "ls /run/current-system/sw/bin").split()
      assert not [t for t in tools if t.startswith("agave-fleet") or t in ("auto-deploy", "clan-secrets-sync")], tools
      assert {"clan", "agave-recipes", "agave-import", "agave-export"} <= set(tools), tools
      space_root(name, "sh -c '! grep -q agave-fleet /run/current-system/sw/bin/clan'")
      space_root(other, "grep -q agave-fleet-deploy /run/current-system/sw/bin/clan")
      # no way to the other instance's front, either way, its root included
      for a, target in ((name, o), (other, g)):
          for port in (22, 80, 443):
              host.fail(f"nixos-container run {a} -- ${nc} -z -w 5 {target} {port}")
      # waiting: nothing of Agave ran, nothing was made
      for unit in ("agave", "agave-setup", "agave-tenant-keys"):
          assert runit(f"{unit}.service", "ActiveState") == "inactive", unit
          assert runit(f"{unit}.service", "ConditionResult") == "no", unit
      space_root(name, "sh -c '! test -e /var/lib/agave/state.db && ! test -e /home/t-infra/fleet'")
      host.fail(f"{as_nginx} nc -z -w 5 {g} 443")
      assert space_root(name, "agave-export 2>/dev/null") == ""

  with subtest("agave-roman: the import takes state, never keys, and refuses what it could not open"):
      H = "/home/t-infra"
      t = "/root/move/t"
      h = f"{t}{H}"
      sec = f"{h}/fleet/secrets/connections"
      state = f"{t}/var/lib/agave/state.db"
      # the other instance's export stands in for an instance that moves here
      host.succeed(f"install -d -m 0700 {t}")
      host.succeed(f"systemd-run -M {other} --pipe --wait --collect -q /run/current-system/sw/bin/agave-export </dev/null > /root/move/fleet.tar")
      names = host.succeed("tar -tf /root/move/fleet.tar").splitlines()
      assert "var/lib/agave/state.db" in names and "home/t-infra/fleet/clan.nix" in names, names[:40]
      for k in (".ssh/id_ed25519", ".ssh/fleet-remote", ".ssh/fleet-secrets", ".config/age/identities"):
          assert f"home/t-infra/{k}" not in names, k
      host.succeed(f"tar -xf /root/move/fleet.tar -C {t}")
      # the old place's keys, one under a name nobody knows, and a sign-in
      host.succeed(f"install -m 0600 /etc/test-vars/space-agave-fleet-tenant-ssh/id_ed25519 {h}/.ssh/id_ed25519")
      host.succeed(f"install -m 0600 /etc/test-vars/space-agave-fleet-tenant-ssh/id_ed25519 {h}/.ssh/id_nas")
      host.succeed(f"install -m 0600 /etc/dave-ssh/id_ed25519 {h}/.ssh/some_key")
      host.succeed(f"install -D -m 0600 /etc/test-vars/space-agave-fleet-tenant-age/identity {h}/.config/age/identities")
      host.succeed(f"sqlite3 {state} \"INSERT INTO sessions VALUES ('s', 'm', 'o', 9999999999)\"")
      host.succeed(f"sqlite3 {state} \"INSERT INTO identities (did, username) VALUES ('did:web:m.example', 'm')\"")
      host.succeed(f"echo hello > {h}/moved.txt")
      # what a hostile tenant could leave: links out of its home, a setuid file
      host.succeed(f"ln -s /etc/shadow {h}/link && ln -s /var/lib/agave-priv {h}/.config/dir && ln -s /etc {h}/.ssh/etc")
      host.succeed(f"cp /run/current-system/sw/bin/true {h}/suid && chmod 4755 {h}/suid")
      shadow = space_root(name, "stat -c '%U %a %Y' /etc/shadow")
      old_r = host.succeed("age-keygen -y /etc/test-vars/space-agave-fleet-tenant-age/identity").strip()
      new_r = host.succeed("age-keygen -y /etc/test-vars/space-agave-roman-tenant-age/identity").strip()
      host.succeed(f"mkdir -p {sec} && echo tok-one | age -r {old_r} -o {sec}/ext-x-token.age")

      def imp(args=""):
          return host.execute(f"tar -cf - -C {t} var home | systemd-run -M {name} --pipe --wait --collect -q /run/current-system/sw/bin/agave-import {args} 2>&1")

      def refused(why):
          rc, out = imp()
          assert rc != 0 and why in out and "tok-one" not in out, (rc, out)
          for p in ("/var/lib/agave-import/imported", "/var/lib/agave-import/staging", "/var/lib/agave/state.db", f"{H}/fleet"):
              space_root(name, f"test ! -e {p}")
          assert runit("agave.service", "ActiveState") == "inactive"

      # a secret only the old identity opens
      refused("ext-x-token.age")
      host.succeed(f"echo tok-one | age -r {old_r} -r {new_r} -o {sec}/ext-x-token.age")
      # a database newer than this server
      version = host.succeed(f"sqlite3 {state} 'PRAGMA user_version'").strip()
      assert int(version) >= 42, version
      host.succeed(f"sqlite3 {state} 'PRAGMA user_version = 9999'")
      refused("schema 9999")
      host.succeed(f"sqlite3 {state} 'PRAGMA user_version = {version}'")
      # a trigger that could put a sign-in back
      host.succeed(f"sqlite3 {state} \"CREATE TRIGGER t AFTER DELETE ON dongle_tokens BEGIN DELETE FROM sessions; END\"")
      refused("triggers")
      host.succeed(f"sqlite3 {state} 'DROP TRIGGER t'")
      host.succeed(f"mkfifo {h}/pipe")
      # a link where a tree belongs
      host.succeed(f"mv {t}/var/lib/agave-priv /root/move/priv && ln -s /etc {t}/var/lib/agave-priv")
      refused("is a link")
      host.succeed(f"rm {t}/var/lib/agave-priv && mv /root/move/priv {t}/var/lib/agave-priv")
      host.succeed(f"mkdir -p {t}/var/lib/agave-priv/tunnel-keys && echo x > {t}/var/lib/agave-priv/tunnel-keys/x && ln {t}/var/lib/agave-priv/tunnel-keys/x {h}/shared")
      refused("hard link")
      host.succeed(f"rm {h}/shared {t}/var/lib/agave-priv/tunnel-keys/x && ln -s /etc/shadow {t}/var/lib/agave-priv/tunnel-keys/x")
      refused("agave-priv")
      host.succeed(f"rm {t}/var/lib/agave-priv/tunnel-keys/x && mv {h}/.config /root/move/config && ln -s {H}/dotcfg {h}/.config")
      refused("is a link")
      host.succeed(f"rm {h}/.config && mv /root/move/config {h}/.config")
      # a secret two computers share, as clan writes it: not the tenant's to open
      host.succeed(
          f"cd {h}/fleet/secrets && for m in m1 m2; do mkdir -p age-keys/machines/$m && age-keygen -pq=false -o /root/move/$m 2>/dev/null"
          f" && age-keygen -y /root/move/$m | tr -d '\\n' > age-keys/machines/$m/pub && age -r {new_r} -o age-keys/machines/$m/key.age /root/move/$m; done"
          " && mkdir -p clan-vars/shared/g/f && for m in m1 m2; do cat age-keys/machines/$m/pub; echo; done > clan-vars/shared/g/f/secret.age.recipients"
          " && echo s | age -R clan-vars/shared/g/f/secret.age.recipients -o clan-vars/shared/g/f/secret.age"
      )

      rc, out = imp()
      print(out)
      assert rc == 0 and "left out: .ssh/some_key" in out, out
      for unit in ("agave-tenant-keys", "agave-setup", "agave", "agave-llm-anthropic", "agave-llm-inference"):
          host.wait_until_succeeds(f"nixos-container run {name} -- systemctl is-active {unit}.service", timeout=120)
      # its own keys, not the copied ones
      for path, want in ((".ssh/id_ed25519", "${pub "tenant-agave-roman.pub"}"), (".ssh/id_nas", "${pub "key-nas-agave-roman.pub"}")):
          assert space_root(name, f"cat {H}/{path}.pub").split()[1] == want.split()[1], path
      for p in (".ssh/some_key", ".ssh/previous", ".config/sops"):
          space_root(name, f"test ! -e {H}/{p}")
      assert space_root(name, f"age-keygen -y {H}/.config/age/identities").strip() == new_r
      # the state came along, the sign-ins did not; its fleet names this instance now
      assert space_root(name, f"cat {H}/moved.txt").strip() == "hello"
      db = f"/var/lib/nixos-containers/{name}/var/lib/agave/state.db"
      out = host.succeed(f"sqlite3 -readonly {db} 'SELECT count(*) FROM sessions; SELECT count(*) FROM identities'")
      assert out.split() == ["0", "1"], out
      clan_nix = space_root(name, f"cat {H}/fleet/clan.nix")
      assert "${hosts.agave-roman}" in clan_nix and new_r in clan_nix and old_r not in clan_nix, clan_nix
      out = space_root(name, f"stat -c '%U %a' {H} /var/lib/agave").split()
      assert out == ["t-infra", "700", "agave", "700"], out
      assert space_root(name, "stat -c '%U %a %Y' /etc/shadow") == shadow
      assert space_root(name, f"find {H} -perm /6000").strip() == ""
      # it answers on its own name, through the front only
      host.wait_until_succeeds(f"{as_nginx} nc -z -w 5 {g} 443", timeout=60)
      out = host.succeed(f"{as_nginx} curl -sk -o /dev/null -w '%{{http_code}}' --resolve ${hosts.agave-roman}:443:{g} https://${hosts.agave-roman}/auth/login")
      assert out.strip() in ("200", "302", "303"), out
      host.fail(f"runuser -u tenant -- nc -z -w 5 {g} 443")
      # a second import only on purpose; the state before it stays in previous
      rc, out = imp()
      assert rc != 0 and "--replace" in out, out
      rc, out = imp("--replace")
      assert rc == 0, out
      space_root(name, "test -e /var/lib/agave-import/previous/var/lib/agave/state.db")
      host.wait_until_succeeds(f"nixos-container run {name} -- systemctl is-active agave.service", timeout=60)
      # an import cut off between the moves: nothing starts, and repeating it keeps the state from before
      I = "/var/lib/agave-import"
      space_root(name, "systemctl stop agave.service agave-setup.service agave-tenant-keys.service")
      # The assert below failed once (2026-12-28), state not recorded. Guess, not reproduced: stopped
      # moments after its start it ended as failed, which a start its condition skips leaves as is.
      print("agave.service after the stop:", runit("agave.service", "ActiveState"), runit("agave.service", "Result"))
      space_root(name, "systemctl reset-failed agave.service")
      space_root(name, f"sh -c 'rm -r {I}/previous {I}/imported && mkdir -p {I}/previous/var/lib && mv /var/lib/agave {I}/previous/var/lib/ && touch {I}/previous/var/lib/agave/before && mkdir /var/lib/agave && touch {I}/moving'")
      space_root(name, "systemctl start agave.service")
      state_now = runit("agave.service", "ActiveState")
      assert state_now == "inactive", state_now
      host.fail(f"nixos-container run {name} -- agave-export")
      rc, out = imp("--replace")
      assert rc == 0, out
      space_root(name, f"test -e {I}/previous/var/lib/agave/before")
      space_root(name, f"test ! -e {I}/moving")
      host.wait_until_succeeds(f"nixos-container run {name} -- systemctl is-active agave.service", timeout=60)

  with subtest("agave-roman: a rotated tenant key keeps the old one until the fleet knows the new one"):
      def restarted():
          # what a deploy does for a changed var
          host.succeed(f"systemctl restart container@{name}.service")
          host.wait_until_succeeds(f"nixos-container run {name} -- systemctl is-active agave.service", timeout=180)

      # a fleet as this repository is one: a flake, no clan.nix, no secrets/
      space_root(name, "sh -c 'mkdir -p /root/f /root/none && touch /root/f/flake.nix'")
      space_root(name, "sh -c 'agave-rekey check /root/f </run/credentials/@system/tenant-age'")
      host.fail(f"nixos-container run {name} -- sh -c 'agave-rekey check /root/none </run/credentials/@system/tenant-age'")
      # nothing replaced: nothing kept
      restarted()
      space_root(name, f"test ! -e {H}/.ssh/previous")
      space_root(name, f"test ! -e {H}/.config/sops/age/keys.txt")
      # the home as it was before a rotation: other keys in place
      root = f"/var/lib/nixos-containers/{name}/root/old"
      space_root(name, "systemctl stop agave.service agave-setup.service agave-tenant-keys.service agave-tenant-keys-keep.service")
      host.succeed(f"install -d -m 0700 {root}")
      host.succeed(f"cp /etc/test-vars/space-agave-fleet-tenant-ssh/id_ed25519 {root}/ssh")
      host.succeed(f"cp /etc/test-vars/space-agave-fleet-tenant-age/identity {root}/age")
      host.succeed(f"echo tok-two | age -r {old_r} -o {root}/two.age")
      for src, dst in (("ssh", ".ssh/id_ed25519"), ("age", ".config/age/identities"), ("two.age", "fleet/secrets/connections/ext-x-token.age")):
          space_root(name, f"install -m 0600 -o t-infra -g t-infra /root/old/{src} {H}/{dst}")
      space_root(name, f"install -D -m 0600 -o t-infra -g t-infra /root/old/two.age {H}/fleet/secrets/model-sources/m.age")
      space_root(name, f"chown t-infra: {H}/fleet/secrets/model-sources")
      restarted()
      want = "${pub "tenant-agave-roman.pub"}".split()[1]
      assert space_root(name, f"cat {H}/.ssh/id_ed25519.pub").split()[1] == want

      def tenant_run(cmd):
          return space_root(name, f"systemd-run --uid=t-infra --pipe --wait --collect -q /run/current-system/sw/bin/bash -lc {shlex.quote(cmd)}")

      status = tenant_run("agave-keys status")
      assert "${pub "tenant-agave-fleet.pub"}".split()[1] in status and old_r in status and new_r in status, status
      ids = tenant_run("ssh -G -F ~/.ssh/config some-host | grep -i ^identityfile")
      assert ids.index("id_ed25519") < ids.index("previous/"), ids
      # what the agent reads with the new identity alone was re-encrypted
      for f in ("connections/ext-x-token.age", "model-sources/m.age"):
          check = f"age -d -i {H}/.config/age/identities {H}/fleet/secrets/{f} | grep -qx tok-two"
          host.wait_until_succeeds(f"nixos-container run {name} -- sh -c {shlex.quote(check)}", timeout=60)
      host.fail(f"nixos-container run {name} -- systemd-run --uid=t-infra --pipe --wait --collect -q /run/current-system/sw/bin/agave-keys drop-previous")
      tenant_run("agave-keys drop-previous --ssh-deployed")
      restarted()
      for p in (".ssh/previous", ".ssh/config.d/previous-keys", ".config/sops/age/keys.txt"):
          space_root(name, f"test ! -e {H}/{p}")
      space_root(name, "rm -r /root/old")
''
