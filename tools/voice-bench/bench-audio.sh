#!/usr/bin/env bash
# Audio bench of the Sophon path, silent (no speaker): device_bench.py plays
# the Voice PE (mic WAVs with an aircon room in them) to a TRANSIENT
# listener (the given device.py/bridge.py, loopback :8791, the real
# Sophon forward), whose ask_hermes goes to mock_gateway.py (the real voice
# brain + the mock HA). Nothing real actuates: the mock is the only HA.
# Run on som as root:  bench-audio.sh <code dir with bridge.py device.py> <out dir> [label]
# Needs: /root/vbench/vr/*.wav (mix_room.py), the bench dir (this dir) at $B.
set -u
CODE=$1 OUT=$2 LABEL=${3:-run}
B=$(cd "$(dirname "$0")" && pwd)
W=${VR:-/root/vbench/vr}
PY=${PY:?python with aiohttp numpy pysilero-vad pyyaml}
mkdir -p "$OUT"
trap 'systemctl stop vr-listener-$LABEL vr-mockgw-$LABEL 2>/dev/null' EXIT
SOCK=$OUT/ask.sock
TOK=/run/secrets/per-machine/som/voice-sophon-device-token/token
systemd-run --unit=vr-mockgw-$LABEL --collect -p MemoryMax=2G -E PATH=/run/current-system/sw/bin \
  -E VB_KEY_CMD=p0-api-key $PY $B/mock_gateway.py --socket $SOCK --log $OUT/asks.jsonl >/dev/null
cat > $OUT/listener.json <<EOF
{"upstream":"ws://sophon/v1/realtime","upstreamSocket":"/run/voice-sophon-forward/sophon.sock","askSocket":"$SOCK",
 "askTimeout":45,"device":true,"host":["127.0.0.1"],"port":8791,"tokenFile":"$TOK","conversationIdle":10,
 "conversationMax":600,"tuningFile":"/nonexistent","nearDb":16}
EOF
systemd-run --unit=vr-listener-$LABEL --collect -p MemoryMax=2G -E PATH=/run/current-system/sw/bin \
  -E PYTHONPATH=$CODE $PY $CODE/bridge.py $OUT/listener.json >/dev/null
timeout 60 bash -c "until [ -S $SOCK ] && ss -ltn | grep -q 127.0.0.1:8791; do sleep 1; done" || { echo "start failed"; exit 1; }

curlu() { curl -s --unix-socket $SOCK "http://x$1" "${@:2}"; }
# case: name | start json | expect (python expr over d = devices) | wavs...
CASES=(
  "en-on|{\"ac\":{\"state\":\"off\",\"temperature\":25}}|d['ac']['state']=='cool' and d['ac']['temperature']==27 and 'heat' not in t['ac']|en-on-n"
  "de-on-correction|{\"ac\":{\"state\":\"off\",\"temperature\":27}}|d['ac']['state']=='cool' and 'heat' not in t['ac']|de-on-n de-kuehlen-n"
  "th-on-26|{\"ac\":{\"state\":\"off\",\"temperature\":27}}|d['ac']['state']=='cool' and d['ac']['temperature']==26|th-on-n"
  "en-hot-then-yes|{\"ac\":{\"state\":\"off\",\"temperature\":27}}|d['ac']['state']=='cool' and 'heat' not in t['ac']|en-hot-n en-yes-n"
  "en-off|{\"ac\":{\"state\":\"cool\",\"temperature\":27}}|d['ac']['state']=='off'|en-off-n"
  "de-temp-while-off|{\"ac\":{\"state\":\"off\",\"temperature\":27}}|d['ac']['state']=='off' and d['ac']['temperature']==24|de-temp-n"
  "th-off|{\"ac\":{\"state\":\"cool\",\"temperature\":27}}|d['ac']['state']=='off'|th-off-n"
  "en-follow-ups|{\"ac\":{\"state\":\"cool\",\"temperature\":27}}|d['ac']['state']=='off' and len(calls)>=1|en-weather-n en-on-n en-off-n"
  "soft-en-on|{\"ac\":{\"state\":\"off\",\"temperature\":27}}|d['ac']['state']=='cool' and 'heat' not in t['ac']|en-on-s"
  "soft-th-cool|{\"ac\":{\"state\":\"heat\",\"temperature\":27}}|d['ac']['state']=='cool'|th-cool-s"
  "soft-de-on|{\"ac\":{\"state\":\"off\",\"temperature\":27}}|d['ac']['state']=='cool' and 'heat' not in t['ac']|de-on-s"
  # 2026-12-15 14:42: far talk right after the request kept Sophon's turn open (no answer)
  "far-talk-after-on|{\"ac\":{\"state\":\"off\",\"temperature\":27}}|d['ac']['state']=='cool' and 'heat' not in t['ac']|en-on-f"
  # 14:53: other people talking at the waker's level right after the request: answered; their talk is no ask (asks <= turns)
  "other-voice-after-on|{\"ac\":{\"state\":\"off\",\"temperature\":27}}|d['ac']['state']=='cool' and 'heat' not in t['ac']|en-on-o"
  # 10 s of German room talk 18 dB under the waker after an answer: never answered, never an ask_hermes
  "room-talk-de|{\"ac\":{\"state\":\"off\",\"temperature\":27}}|d['ac']['state']=='off' and not calls|en-weather-n ~18:talk-de-n"
)
: > $OUT/cases.jsonl
for c in "${CASES[@]}"; do
  IFS='|' read -r name start expect wavs <<<"$c"
  curlu /reset -X POST -d "{\"start\":$start}" >/dev/null
  args=(); for w in $wavs; do case $w in "~"*) args+=("${w%%:*}:$W/${w#*:}.wav");; *) args+=("$W/$w.wav");; esac; done
  t0=$(date +%s)
  : > $SOCK.asks; [ -f $OUT/asks.jsonl ] && cp $OUT/asks.jsonl $SOCK.asks
  timeout 240 $PY $(dirname $CODE/x)/device_bench.py ws://127.0.0.1:8791/v1/device $TOK $OUT/$name "${args[@]}" > $OUT/$name.log 2>&1
  st=$(curlu /state)
  nasks=$(( $(cat $OUT/asks.jsonl 2>/dev/null | wc -l) - $(wc -l < $SOCK.asks) ))
  $PY - "$name" "$expect" "$st" "$OUT/$name.log" "$(echo $wavs | wc -w)" "$nasks" >> $OUT/cases.jsonl <<'PYEOF'
import json, sys
name, expect, st, log, nturns, nasks = sys.argv[1], sys.argv[2], json.loads(sys.argv[3]), sys.argv[4], int(sys.argv[5]), int(sys.argv[6])
d, t, calls = st["devices"], st["trace"], st["calls"]
turns, room = [], []
for l in open(log):
    try:
        j = json.loads(l)
    except ValueError:
        continue
    if "room_db" in j:
        room.append(j)  # room talk: must not be answered
    elif "wav" in j:
        turns.append(j)
answered = sum(1 for j in turns if j.get("bursts"))
room_ok = all(j.get("answered") == 0 and not j.get("listening") for j in room) and nasks <= len(turns)
ok_state = bool(eval(expect))
print(json.dumps({"case": name, "pass": ok_state and answered == len(turns) == nturns - len(room) and room_ok,
                  "state_ok": ok_state, "answered": answered, "turns": len(turns), "room_ok": room_ok, "asks": nasks,
                  "first_audio": [j.get("first_audio") for j in turns], "end": d["ac"],
                  "trace": t["ac"], "calls": calls}))
PYEOF
  tail -1 $OUT/cases.jsonl | cut -c1-220
done
journalctl -u vr-listener-$LABEL --no-pager -o cat > $OUT/listener.log
systemctl stop vr-listener-$LABEL vr-mockgw-$LABEL 2>/dev/null
$PY -c "
import json; r=[json.loads(l) for l in open('$OUT/cases.jsonl')]
print('$LABEL', sum(x['pass'] for x in r), '/', len(r), 'cases passed; turns answered', sum(x['answered'] for x in r), '/', sum(x['turns'] for x in r))
" | tee $OUT/summary.txt
