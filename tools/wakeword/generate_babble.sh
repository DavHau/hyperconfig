#!/usr/bin/env bash
# Room-talk data for a wake word that works while other people talk
# (generate_babble.py builds the mixes). Run after generate.sh:
#   data/talk/en_libritts   other people: Piper LibriTTS-R generator (~800 speakers)
#   data/talk/de_single     German Piper voices
#   data/babble_16k         10 s mixes of 1-6 talkers with room reverb (training
#                           background, AddBackgroundNoise picks them like FMA/AudioSet)
#   data/positives_hey_ctx  "Hey Diggi" right after someone else spoke (positives)
#   data/babble_neg         2-3.2 s of room talk alone (negatives)
#   data/babble_neg2        denser room talk (2-6 talkers), for a v3 (not in v2)
# None of these voices or sentences are in the bench (bench_clips.py uses vit's
# TTS API voices and other sentences; the TV in the bench is movie audio).
set -euo pipefail
WW=${WW:-/var/lib/wakeword}
. "$WW/env.sh"
cd "$WW/psg"
PY=$WW/venv-psg/bin/python
G="$PY -m piper_sample_generator"
D=$WW/data; T=$D/talk
mkdir -p $T
$WW/venv-tfn/bin/python $WW/generate_babble.py sentences $T/en.txt $T/de.txt
[ -f $T/en_libritts/.done ] || { $G $T/en.txt --model models/en_US-libritts_r-medium.pt --max-samples 3000 \
  --batch-size 50 --max-speakers 800 --output-dir $T/en_libritts \
  --length-scales 0.85 1.0 1.15 --noise-scales 0.667 0.8 --noise-scale-ws 0.8 \
  --slerp-weights 0.3 0.5 0.7 && touch $T/en_libritts/.done; }
[ -f $T/de_single/.done ] || { $G $T/de.txt $(printf -- '--model %s ' $D/voices/*.onnx) --max-samples 1200 \
  --output-dir $T/de_single --length-scales 0.9 1.0 1.15 --noise-scales 0.667 0.8 \
  --noise-scale-ws 0.8 && touch $T/de_single/.done; }
cd $WW
$WW/venv-tfn/bin/python $WW/generate_babble.py mix $D
echo babble-done
