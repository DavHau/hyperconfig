# clan-secrets-sync: keep a checkout of the clan vars' encrypted store
# (DavHau/hyperconfig-secrets) level with GitHub's main: `pull` rebases
# local commits onto it, `push` pushes them, never forced. One run at a
# time (a flock in the checkout's git dir; a caller that holds it already
# says so with CLAN_SECRETS_SYNC_LOCKED=1). Used by infra-space's `clan`
# wrapper (./guest.nix, whose header says how) and Agave's
# (../spaces/agave-fleet-deploy.nix).
{
  pkgs,
  lib,
  store,
  runbook,
}:
pkgs.writeShellApplication {
  name = "clan-secrets-sync";
  runtimeInputs = [
    pkgs.git
    pkgs.openssh
    pkgs.util-linux
  ];
  text = ''
    store=${store}
    if ! cd "$store" 2>/dev/null; then
      echo "clan-secrets-sync: no secrets store checkout at $store (infra-space-clone-secrets.service makes it)" >&2
      exit 1
    fi
    export GIT_SSH_COMMAND="ssh -o BatchMode=yes"
    if [ "''${CLAN_SECRETS_SYNC_LOCKED:-}" != 1 ]; then
      exec 9>"$(git rev-parse --git-dir)/clan-secrets-sync.lock"
      flock 9
    fi
    # clan commits to HEAD; only main is synced.
    if [ "$(git symbolic-ref -q HEAD || true)" != refs/heads/main ]; then
      echo "clan-secrets-sync: $store is not on branch main; switch back to it (git switch main)" >&2
      exit 1
    fi

    case "''${1:-}" in
      pull)
        # Exit 2: GitHub has no main yet; the first push makes it.
        rc=0
        git ls-remote --exit-code origin refs/heads/main >/dev/null || rc=$?
        if [ "$rc" = 2 ]; then
          exit 0
        elif [ "$rc" != 0 ]; then
          exit "$rc"
        fi
        # No `+`: a rewritten upstream main fails here instead of
        # being followed.
        # (no background maintenance: it would keep a deploy's locks open)
        git -c maintenance.auto=false fetch --quiet origin refs/heads/main:refs/remotes/origin/main
        if ! git rev-parse -q --verify refs/heads/main >/dev/null; then
          # cloned while GitHub had no main: take it as it is now
          git merge --quiet --ff-only refs/remotes/origin/main
        elif ! git rebase --quiet refs/remotes/origin/main; then
          if [ -e "$(git rev-parse --git-path rebase-merge)" ] || [ -e "$(git rev-parse --git-path rebase-apply)" ]; then
            mapfile -t conflicts < <(git diff --name-only --diff-filter=U)
            git rebase --abort
            {
              echo "clan-secrets-sync: local commits in $store conflict with GitHub's main in:"
              printf '  %s\n' "''${conflicts[@]}"
              echo "The rebase was aborted: main is back at the local commits, nothing is lost."
              echo ${lib.escapeShellArg "Resolve it by hand: ${runbook}."}
            } >&2
          fi
          exit 1
        fi
        ;;
      push)
        git rev-parse -q --verify refs/heads/main >/dev/null || exit 0
        if git rev-parse -q --verify refs/remotes/origin/main >/dev/null \
          && [ "$(git rev-list --count refs/remotes/origin/main..refs/heads/main)" = 0 ]; then
          exit 0
        fi
        git push --quiet origin refs/heads/main:refs/heads/main
        ;;
      *)
        echo "usage: clan-secrets-sync pull|push" >&2
        exit 2
        ;;
    esac
  '';
}
