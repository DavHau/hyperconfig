# agave-fleet-sync-metrics: how far Agave's working copy is behind GitHub's
# main, and whether its force-push gate is closed (./agave-fleet-sync-metrics.nix, the
# alert in ../monitoring-alerts.nix). Runs in the agave-fleet guest as the
# tenant (som's textfile unit starts it with `systemd-run -M`, and keeps
# only well-formed agave_fleet_* lines of its stdout), so it reads only the
# tenant's own repository and keys and crosses no user boundary.
#
# Lag: GitHub's main is fetched into a private ref of the working copy
# (refs/agave-metrics/main, like the gate's refs/agave-gate/main; never
# the tracking ref, which the gate and Agave's sync own; straight to
# GitHub, not through the gate, so a closed gate is measured, not hidden)
# and compared with HEAD. The oldest main commit HEAD lacks is remembered
# with the time this probe first saw it missing; lag = now - that time (0
# when HEAD has all of main). Commit dates are not used: a commit can be
# pushed long after it was made. A failed fetch exits 1 (som keeps the last
# file, whose timestamp then goes stale).
set -u
home=${AGAVE_FLEET_HOME:-/home/t-infra}
fleet=${AGAVE_FLEET_DIR:-$home/fleet}
gate=$home/.cache/agave-fleet-gate
dir=${AGAVE_FLEET_METRICS_DIR:-$home/.cache/agave-fleet-sync-metrics}
url=${AGAVE_FLEET_MAIN_URL:-git@github.com:DavHau/hyperconfig.git}
now=$(date +%s)
mkdir -p "$dir"

if [ -e "$gate/force-pushed" ]; then
  closed=1 since=$(stat -c %Y "$gate/force-pushed")
else
  closed=0 since=$now
fi

git -C "$fleet" rev-parse -q --verify HEAD >/dev/null || { echo "no working copy at $fleet" >&2; exit 1; }
GIT_SSH_COMMAND=${AGAVE_FLEET_SSH:-"ssh -F /dev/null -i $home/.ssh/fleet-remote -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 -o UserKnownHostsFile=@knownHosts@ -o StrictHostKeyChecking=yes"} \
  timeout 90 git -C "$fleet" -c gc.auto=0 -c maintenance.auto=false fetch -q --no-tags --no-write-fetch-head "$url" "+refs/heads/main:refs/agave-metrics/main" ||
  { echo "fetching GitHub's main failed" >&2; exit 1; }

oldest=$(git -C "$fleet" rev-list --reverse refs/agave-metrics/main --not HEAD | head -n 1)
missing=$(git -C "$fleet" rev-list --count refs/agave-metrics/main --not HEAD)
lag=0
if [ -n "$oldest" ]; then
  { read -r seen at _ <"$dir/oldest-missing"; } 2>/dev/null || seen=''
  if [ "$seen" != "$oldest" ] || ! [[ ${at:-} =~ ^[0-9]+$ ]]; then
    at=$now
    echo "$oldest $at" >"$dir/oldest-missing.tmp" && mv "$dir/oldest-missing.tmp" "$dir/oldest-missing"
  fi
  lag=$((now - at))
else
  rm -f "$dir/oldest-missing"
fi

echo "# TYPE agave_fleet_sync_lag_seconds gauge"
echo "agave_fleet_sync_lag_seconds $lag"
echo "# TYPE agave_fleet_sync_missing_commits gauge"
echo "agave_fleet_sync_missing_commits $missing"
echo "# TYPE agave_fleet_gate_closed gauge"
echo "agave_fleet_gate_closed $closed"
echo "# TYPE agave_fleet_gate_closed_seconds gauge"
echo "agave_fleet_gate_closed_seconds $((now - since))"
