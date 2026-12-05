# afk worktree age-out (./default.nix): an idle task-isolation dir and an
# idle PR-checkout worktree go (the repo's .git/worktrees entry pruned),
# a fresh one and one whose owner process runs stay, symlinks are not
# followed, another user's tree is handled as that user.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "afk-worktree-age-out";
  nodes.machine = {
    imports = [ ./default.nix ];
    users.users.alice.isNormalUser = true;
    users.users.bob.isNormalUser = true;
    environment.systemPackages = [ pkgs.git ];
  };

  testScript = ''
    import shlex

    def alice(cmd):
        return machine.succeed("su - alice -c " + shlex.quote(cmd))

    wt = "/home/alice/.omp/profiles/afk/wt"
    machine.wait_for_unit("multi-user.target")
    machine.succeed("systemctl stop afk-worktree-age-out.timer")

    alice(
        "git config --global user.email a@b && git config --global user.name a"
        " && git init -q ~/repo && cd ~/repo && echo x > f && git add f && git commit -qm init"
        f" && mkdir -p {wt}/told/m/sub {wt}/tlive/m"
        f" && echo x > {wt}/told/m/sub/f && echo x > {wt}/tlive/m/f"
        f" && git -C ~/repo worktree add -q {wt}/prold"
        f" && git init -q {wt}/told/m"
        f" && mkdir -p {wt}/towned/m && echo x > {wt}/towned/m/f"
        f" && mkdir -p {wt}/tro/m/ro && echo x > {wt}/tro/m/ro/f && chmod a-w {wt}/tro/m/ro"
        # relative gitdir pointer (worktree.useRelativePaths)
        f" && git -C ~/repo -c worktree.useRelativePaths=true worktree add -q {wt}/prrel"
        f" && mkdir -p {wt}/tcwd/m && echo x > {wt}/tcwd/m/f"
        # an owner marker that is a FIFO: kept, nothing stalls
        f" && mkdir -p {wt}/tfifo/m && echo x > {wt}/tfifo/m/f && mkfifo {wt}/tfifo/.omp-isolation-owner.json"
    )
    alice(f"grep -q '^gitdir: \\.\\.' {wt}/prrel/.git")
    # Outside wt, reached only through symlinks.
    machine.succeed(
        "mkdir -p /srv/outside && echo keep > /srv/outside/f",
        f"su alice -c 'ln -s /srv/outside {wt}/told/m/link && ln -s /srv/outside {wt}/linkentry'",
    )
    # bob's legacy ~/.omp/wt
    machine.succeed("su - bob -c 'mkdir -p ~/.omp/wt/tbob/m ~/.omp/wt/tpark/m && echo x > ~/.omp/wt/tbob/m/f && echo x > ~/.omp/wt/tpark/m/f'")
    # bob's home is reached through a symlink (/proc shows the real path).
    machine.succeed("mv /home/bob /srv/bobhome && ln -s /srv/bobhome /home/bob")
    # A wt dir its home's user does not own is left alone.
    machine.succeed("su - bob -c 'mkdir -p ~/.omp/profiles/x' && mkdir /home/bob/.omp/profiles/x/wt"
                    " && mkdir /home/bob/.omp/profiles/x/wt/troot && echo x > /home/bob/.omp/profiles/x/wt/troot/f")
    alice("test -d ~/repo/.git/worktrees/prold")

    # A running owner (with its start token) keeps towned whatever its age.
    machine.succeed("systemd-run --uid=alice --unit=owner sleep 100000")
    pid = machine.succeed("systemctl show -P MainPID owner.service").strip()
    tok = machine.succeed(f"awk '{{ sub(/.*\\) /, \"\"); print $20 }}' /proc/{pid}/stat").strip()
    alice(f"""printf '{{"pid":{pid},"id":"x","startToken":"{tok}"}}' > {wt}/towned/.omp-isolation-owner.json""")
    # A dead owner does not.
    alice(f"""printf '{{"pid":999999,"id":"y","startToken":"1"}}' > {wt}/told/.omp-isolation-owner.json""")

    # 20 days on: all idle; tlive is touched again.
    machine.succeed("date -s \"$(date -d '+20 days')\"")
    alice(f"echo again > {wt}/tlive/m/new")
    # A process working in an idle tree keeps it.
    machine.succeed(f"systemd-run --uid=alice -p WorkingDirectory={wt}/tcwd/m --unit=parked sleep 100000")
    machine.succeed("systemd-run --uid=bob -p WorkingDirectory=/home/bob/.omp/wt/tpark/m --unit=parked-bob sleep 100000")

    out = machine.succeed("afk-worktree-age-out --dry-run 2>&1")
    print(out)
    assert f"alice: WOULD DELETE {wt}/told " in out, out
    assert f"alice: WOULD DELETE {wt}/prold " in out, out
    assert "bob: WOULD DELETE /home/bob/.omp/wt/tbob " in out, out
    assert f"{wt}/tlive" not in out, out
    assert f"KEPT (owner process still runs, or odd owner marker): {wt}/towned" in out, out
    assert f"KEPT (owner process still runs, or odd owner marker): {wt}/tfifo" in out, out
    assert f"KEPT (a process works in it): {wt}/tcwd" in out, out
    assert "bob: KEPT (a process works in it): /home/bob/.omp/wt/tpark" in out, out
    assert "bob: SKIPPED /home/bob/.omp/profiles/x/wt: owned by root" in out, out
    machine.succeed(f"test -e {wt}/told/m/sub/f")

    machine.succeed("systemctl start afk-worktree-age-out.service")
    jlog = machine.wait_until_succeeds(
        "journalctl -o cat -t afk-worktree-age-out | grep -q '^bob: deleted 1 ' && journalctl -o cat -t afk-worktree-age-out", timeout=30)
    print(jlog)
    assert f"alice: deleted {wt}/told size=" in jlog and "age=20d" in jlog, jlog
    assert "pruned worktree metadata in /home/alice/repo/.git" in jlog, jlog
    machine.fail(f"test -e {wt}/told")
    machine.fail(f"test -e {wt}/prold")
    machine.fail(f"test -e {wt}/tro")
    machine.fail("test -e /home/bob/.omp/wt/tbob")
    # git metadata of the removed PR checkout is gone, the repo is fine.
    machine.fail(f"test -e {wt}/prrel")
    alice("test ! -e ~/repo/.git/worktrees/prold && test ! -e ~/repo/.git/worktrees/prrel && cd ~/repo && ! git worktree list | grep -q prold && git status -s")
    # Kept: the fresh tree whole, the owned one, symlink targets and the
    # symlink entry itself.
    machine.succeed(f"test -e {wt}/tlive/m/f && test -e {wt}/tlive/m/new && test -e {wt}/towned/m/f && test -e {wt}/tcwd/m/f && test -e {wt}/tfifo/m/f")
    machine.succeed("test -e /home/bob/.omp/profiles/x/wt/troot/f && test -e /home/bob/.omp/wt/tpark/m/f")
    machine.succeed("test \"$(cat /srv/outside/f)\" = keep")
    machine.succeed(f"test -L {wt}/linkentry")
    machine.fail("afk-worktree-age-out --dry-run --days 0")
  '';
}
