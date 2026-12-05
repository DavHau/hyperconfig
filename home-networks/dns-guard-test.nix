# `checks.dns-guard`: ./dns-guard.sh under busybox sh (the router's shell),
# with uci/netstat/dig/logger stubbed: the respawn patch (idempotent), and
# the watchdog's decisions (healthy, one failure, two failures = restart,
# missing TCP listener = failure, GL's DNS not in secure mode = no-op).
{ busybox, runCommand, util-linux }:
runCommand "dns-guard-test" { nativeBuildInputs = [ busybox util-linux ]; } ''
  set -eu
  t=$PWD/t; mkdir -p $t/bin
  cat > $t/bin/uci <<'EOF'
  #!/bin/sh
  case "$*" in
    *mode) cat $T/mode ;;
    *proto) echo doh ;;
  esac
  EOF
  cat > $t/bin/netstat <<'EOF'
  #!/bin/sh
  [ -e $T/listen ] && echo "tcp 0 0 :::5453 :::* LISTEN 1/dnsproxy"
  true
  EOF
  cat > $t/bin/dig <<'EOF'
  #!/bin/sh
  [ -e $T/answers ]
  EOF
  cat > $t/bin/logger <<'EOF'
  #!/bin/sh
  echo "$*" >> $T/log
  EOF
  chmod +x $t/bin/*
  export T=$t PATH=$t/bin:$PATH
  export DNS_GUARD_INIT=$t/init DNS_GUARD_STATE=$t/fails DNS_GUARD_LOCK=$t/lock

  init() {
    printf '%s\n' '#!/bin/sh /etc/rc.common' 'start_service() {' '    procd_set_param stderr 1' \
      '    procd_set_param respawn' '}' > $t/init
  }
  guard() { busybox sh ${./dns-guard.sh} "$@"; }
  restarts() { cat $t/restarts 2>/dev/null | wc -l; }
  fail() { echo "FAIL: $*"; cat $t/log 2>/dev/null; exit 1; }

  # --- the respawn patch
  init
  [ "$(guard --patch)" = patched ] || fail "first --patch"
  grep -q '^    procd_set_param respawn 3600 5 0 # dns-guard' $t/init || fail "patched line"
  [ "$(guard --patch)" = ok ] || fail "second --patch is not a no-op"
  [ "$(grep -c 'respawn' $t/init)" = 1 ] || fail "patch duplicated lines"

  # --- the watchdog (the init script is now a stub recording "restart",
  # with the respawn line already patched so step 1 leaves it alone)
  printf '%s\n' '#!/bin/sh' '# procd_set_param respawn 3600 5 0' 'echo "$1" >> $T/restarts' > $t/init
  chmod +x $t/init
  echo secure > $t/mode
  touch $t/listen $t/answers
  guard; [ ! -e $t/fails ] && [ "$(restarts)" = 0 ] || fail "healthy run acted"

  rm $t/answers
  guard; [ "$(cat $t/fails)" = 1 ] && [ "$(restarts)" = 0 ] || fail "1st failure restarted or not counted"
  guard; [ ! -e $t/fails ] && [ "$(restarts)" = 1 ] || fail "2nd failure did not restart"
  grep -q 'restarting it' $t/log || fail "restart not logged"

  touch $t/answers; rm $t/listen
  guard; guard; [ "$(restarts)" = 2 ] || fail "missing TCP listener not treated as failure"

  touch $t/listen; echo 1 > $t/fails
  guard; [ ! -e $t/fails ] || fail "recovery did not reset the count"
  grep -q 'answers on :5453 again' $t/log || fail "recovery not logged"

  rm $t/answers; echo auto > $t/mode
  guard; guard; [ "$(restarts)" = 2 ] && [ ! -e $t/fails ] || fail "acted while GL DNS is not secure"

  # a held lock (an overlapping run) is a no-op
  echo secure > $t/mode
  ( flock 9; guard; guard; [ "$(restarts)" = 2 ] || fail "ran under a held lock" ) 9>$t/lock

  echo ok > $out
''
