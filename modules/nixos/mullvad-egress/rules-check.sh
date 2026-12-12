# Usage: mullvad-egress-rules-check IFACE EXPECTED
# Checks that every routing rule ./egress.nix gives IFACE is in the kernel
# and, if one is missing, has networkd reconfigure the link and checks
# again. EXPECTED holds one rule per line:
#   <-4|-6> <priority> <selector...> table <table> <suppress_prefixlength|->
# where the selector is `uidrange A-B`, `iif NAME` or `to PREFIX`.
# Rules are only checked while networkd reports IFACE configured: with the
# link gone or failed its rules are gone by design (the kill switch holds).
# Rules of an `iif` whose interface does not exist are skipped (networkd
# postpones them too). Exits 1 if rules are still missing after the
# reconfigure, so the unit shows up failed.
iface=$1
expected=$2

# networkd's setup state of the link (configuring, configured, failed,
# ...), empty when the link does not exist; "down" when the link is down
# (networkd then drops its rules on purpose).
state() {
  { networkctl list --no-legend "$iface" 2>/dev/null || true; } |
    awk '{ print ($4 == "off" || $4 == "no-carrier") ? "down" : $5 }'
}

missing() {
  local fam prio rest sel tbl sup out
  while read -r fam prio rest; do
    [ -n "$fam" ] || continue
    sel=${rest% table *}
    tbl=${rest##* table }
    sup=${tbl#* }
    tbl=${tbl%% *}
    if [[ $sel == iif\ * ]] && ! ip link show "${sel#iif }" >/dev/null 2>&1; then
      continue
    fi
    # shellcheck disable=SC2086 # sel is several words on purpose
    out=$(ip "$fam" rule show priority "$prio" $sel table "$tbl" 2>/dev/null || true)
    if [ "$sup" = - ]; then
      out=$(grep -v suppress_prefixlength <<<"$out" || true)
    else
      out=$(grep -F "suppress_prefixlength $sup" <<<"$out" || true)
    fi
    [ -n "$out" ] || echo "$fam $prio $rest"
  done <"$expected"
}

# Right after networkd (re)starts the link may not exist yet or still be
# configuring.
for _ in $(seq 60); do
  case $(state) in
    configured | failed | unmanaged | linger | down) break ;;
  esac
  sleep 1
done
s=$(state)
if [ -z "$s" ] && ip link show "$iface" >/dev/null 2>&1; then
  echo "<2>$iface exists but networkctl reports no state for it; cannot check its rules"
  exit 1
fi
if [ "$s" != configured ]; then
  echo "$iface is not configured (state: ${s:-no link}); nothing to check"
  exit 0
fi

# Quiet when all is well: the timer runs this every few minutes.
gone=$(missing)
[ -z "$gone" ] && exit 0
while read -r l; do echo "<3>missing routing rule of $iface: $l"; done <<<"$gone"
echo "<3>reconfiguring $iface to restore $(grep -c . <<<"$gone") missing rule(s)"
networkctl reconfigure "$iface" || true

for _ in $(seq 30); do
  sleep 1
  [ "$(state)" = configured ] && [ -z "$(missing)" ] && {
    echo "<5>$iface: all rules restored"
    exit 0
  }
done
while read -r l; do echo "<2>still missing after reconfigure: $l"; done <<<"$(missing)"
exit 1
