# agave-fleet-gate HOST PORT: the ProxyCommand of the tenant's ssh
# connections to github.com (Agave's sync, the agent's git, the deploy),
# from ~/.ssh/config.d/github (./agave-fleet-deploy.nix, header). It
# guards against accidents, not against an agent that means harm (one could
# name another host or ProxyCommand=none).
#
# Before it connects, it checks that GitHub's main still contains every
# main this working copy knew: the one the gate saw last, and the tracking
# ref refs/remotes/remote/main (which a push of Agave's moves). If not,
# main was force-pushed: Agave's sync must not fetch and merge the
# rewritten main into a working copy that still holds the dropped commits
# (its next push would bring them back). The connection then fails with a
# line saying so, and the marker file starts agave-fleet-follow-main, which
# moves the working copy onto the new main (keeping Agave's own commits)
# and removes the marker. Until then every GitHub connection of the tenant
# fails the same way.
#
# Fails closed: when the check itself can't run (GitHub unreachable, its
# own lock busy), the connection fails too, with why. Its budget stays well
# under the 120 s Agave's sync gives a remote call.
set -u
host=$1 port=$2
fleet=${AGAVE_FLEET_DIR:-$HOME/fleet}
gate=$HOME/.cache/agave-fleet-gate
mkdir -p "$gate"
connect() { exec socat STDIO "TCP:$host:$port"; }
closed() { echo "agave-fleet: $*" >&2; exit 1; }

if [ -e "$gate/force-pushed" ]; then
  closed "GitHub's main was force-pushed; the working copy is being moved onto the new main (agave-fleet-follow-main). Try again in a minute. $(head -c 300 "$gate/note" 2>/dev/null)"
fi
# nothing to protect yet (before Agave's Connect)
git -C "$fleet" rev-parse --git-dir >/dev/null 2>&1 || connect
git -C "$fleet" remote get-url remote >/dev/null 2>&1 || connect

exec 8>"$gate/lock"
flock -w 10 8 || closed "the force-push check is busy (another connection checks right now); try again"
ssh_cmd="ssh -F /dev/null -i $HOME/.ssh/fleet-remote -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 -o UserKnownHostsFile=@knownHosts@ -o StrictHostKeyChecking=yes"
new=$(GIT_SSH_COMMAND=$ssh_cmd timeout 30 git -C "$fleet" ls-remote remote refs/heads/main 2>/dev/null | cut -f1)
[ -n "$new" ] || closed "could not read GitHub's main for the force-push check (GitHub unreachable?)"
last=$(cat "$gate/last" 2>/dev/null || true)
tracking=$(git -C "$fleet" rev-parse -q --verify refs/remotes/remote/main 2>/dev/null || true)
if [ "$new" = "$last" ] && { [ -z "$tracking" ] || [ "$tracking" = "$new" ]; }; then connect; fi
if ! git -C "$fleet" cat-file -e "$new^{commit}" 2>/dev/null; then
  GIT_SSH_COMMAND=$ssh_cmd timeout 60 git -C "$fleet" fetch -q --no-tags remote "+refs/heads/main:refs/agave-gate/main" 2>/dev/null ||
    closed "could not fetch GitHub's main for the force-push check"
fi
git -C "$fleet" update-ref refs/agave-gate/main "$new" 2>/dev/null
lost=''
for k in $last $tracking; do
  git -C "$fleet" cat-file -e "$k^{commit}" 2>/dev/null || continue
  git -C "$fleet" merge-base --is-ancestor "$k" "$new" 2>/dev/null || { lost=$k; break; }
done
if [ -z "$lost" ]; then
  echo "$new" >"$gate/last.tmp" && mv "$gate/last.tmp" "$gate/last"
  connect
fi
# main lost $lost: a force-push
echo "$lost $new" >"$gate/force-pushed"
closed "GitHub's main was force-pushed (it no longer holds $lost); moving the working copy onto the new main $new first. Try again in a minute."
