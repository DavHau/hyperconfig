# One round of ./portforward.nix: renew the NAT-PMP mapping, publish its port.
# Args: <gateway> <user> <nft set: family table set> <port file> <units>
#       <interface> <retry seconds> [<fallback mark> [<search mark>]]
gateway=$1
user=$2
read -r -a set <<<"$3"
portfile=$4
read -r -a units <<<"${5:-}"
iface=$6
retryFor=$7
# the failover's mark while the tunnel's users are on its fallback tunnel
# (./failover.sh): no mapping to renew then, the gateway is unreachable
fallbackMark=${8:-}
if [ -n "$fallbackMark" ] && [ -e "$fallbackMark" ]; then
  echo "users of $iface are on the fallback tunnel; no mapping until a relay answers"
  exit 0
fi
# the failover moves the peer through its relays right now (its
# `searching` mark, next to `fallback`): a mapping now would be on a relay
# it may leave in seconds and restart the units for a port about to
# change; the round after the search maps on the relay it ended on. A mark
# older than 20 min is a killed run's (the next failover run clears it).
searchMark=${9:-}
if [ -n "$searchMark" ] && [ -e "$searchMark" ]; then
  since=$(cat "$searchMark" 2>/dev/null || true)
  if [[ $since =~ ^[0-9]+$ ]] && [ $(($(date +%s) - since)) -lt 1200 ]; then
    echo "the failover is searching a relay for $iface; no mapping until it settles"
    exit 0
  fi
fi

current=$(cat "$portfile" 2>/dev/null || true)
[[ $current =~ ^[1-9][0-9]{0,4}$ ]] || current=
# a ruleset reload emptied the set: put the known port back before asking
[ -z "$current" ] || nft add element "${set[@]}" "{ tcp . $current, udp . $current }"

# one mapping request as the tunnel's user; prints the public port, or
# natpmpc's last output lines (prefixed "!") when it got none
map() {
  local out port
  out=$(setpriv --reuid="$user" --regid="$user" --clear-groups --inh-caps=-all \
    timeout 8 natpmpc -a 1 0 "$1" 60 -g "$gateway" 2>&1) || true
  port=$(sed -n 's/^Mapped public port \([0-9][0-9]*\) protocol .* lifetime .*/\1/p' <<<"$out" | tail -n 1)
  if [ -n "$port" ]; then
    echo "$port"
  else
    echo "!$(tail -n 2 <<<"$out" | tr '\n' ' ')"
  fi
}

usable() { [[ $udp =~ ^[1-9][0-9]{0,4}$ ]] && [ "$udp" -le 65535 ] && [ "$udp" = "$tcp" ]; }
handshake() { wg show "$iface" latest-handshakes 2>/dev/null | awk '$2 > 0 { ok = 1 } END { exit !ok }'; }

# A tunnel that just came up (a switch recreating it, boot) has no
# handshake yet, and the provider's NAT-PMP refuses or ignores requests
# for a while after it: retry (the requests themselves start the
# handshake) for up to `retryFor` seconds; only a round that got nothing
# by then fails, so a tunnel that never maps still fails loudly.
deadline=$((SECONDS + retryFor))
tries=0
while :; do
  tries=$((tries + 1))
  udp=$(map udp)
  tcp=$(map tcp)
  usable && break
  if [ "$SECONDS" -ge "$deadline" ]; then
    hs=yes
    handshake || hs=no
    echo "<4>no usable mapping from $gateway after $tries tries (handshake on $iface: $hs; udp: '${udp}', tcp: '${tcp}'); keeping ${current:-none}"
    exit 1
  fi
  echo "try $tries: no usable mapping yet (udp: '${udp}', tcp: '${tcp}'); retrying"
  sleep 1
done
[ "$tries" -eq 1 ] || echo "mapped after $tries tries"

if [ "$udp" != "$current" ]; then
  echo "forwarded port: ${current:-none} -> $udp"
  nft add element "${set[@]}" "{ tcp . $udp, udp . $udp }"
  [ -z "$current" ] || nft delete element "${set[@]}" "{ tcp . $current, udp . $current }" || true
  printf '%s\n' "$udp" >"$portfile.tmp"
  mv "$portfile.tmp" "$portfile"
  current=$udp
  for u in "${units[@]}"; do
    systemctl try-restart --no-block "$u" || echo "<4>try-restart $u failed"
  done
fi
# idempotent; puts it back after a ruleset reload emptied the set
nft add element "${set[@]}" "{ tcp . $current, udp . $current }"
