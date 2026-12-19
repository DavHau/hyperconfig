#!/usr/bin/env bash
# Wake noise bench on vit (silent, CPU only). bench.sh detect|fa <tag> [extra models json]
set -euo pipefail
WW=/var/lib/wakeword; cd $WW; . env.sh
M=/root/vpe-build/esphome; C=$M/.esphome/micro_wake_word
B=$WW/bench; mkdir -p $B/out
export OMP_NUM_THREADS=1 TF_NUM_INTEROP_THREADS=1 TF_NUM_INTRAOP_THREADS=1
export WB_VAD=$C/26089d69/vad.tflite WB_RIRS=$WW/data/mit_rirs
export WB_SETS="{\"hey\": [\"$B/clips/pos_hey_diggi\", \"$B/clips/pos_hey_diggi_th\", \"$WW/data/heldout_pos_hey\"],
 \"okay\": [\"$B/clips/pos_okay_diggi\", \"$B/clips/pos_okay_diggi_th\", \"$WW/data/heldout_pos\"],
 \"nabu\": [\"$B/clips/pos_okay_nabu\", \"$B/clips/pos_okay_nabu_th\"]}"
export WB_MODELS=${WB_MODELS:-"{\"hey_diggi\": {\"path\": \"$M/hey_diggi/hey_diggi.tflite\", \"window\": 5, \"set\": \"hey\", \"cutoffs\": [143, 176, 196, 217, 230]},
 \"okay_diggi\": {\"path\": \"$M/okay_diggi/okay_diggi.tflite\", \"window\": 5, \"set\": \"okay\", \"cutoffs\": [143, 176, 204]},
 \"okay_nabu\": {\"path\": \"$C/38c58046/okay_nabu.tflite\", \"window\": 5, \"set\": \"nabu\", \"cutoffs\": [143, 176, 217]}}"}
mode=$1; tag=$2; shift 2
TV="/var/lib/dub-bench/ref/batman-lh1/en.flac /var/lib/dub-bench/sections/cosmos-c4/en.flac"
DP=$WW/data/negative_datasets/dinner_party_eval
if [ "$mode" = detect ]; then
  venv-tfn/bin/python bench/wake_bench.py detect $B/out/detect-$tag.json $B/clips $TV "$@"
else
  venv-tfn/bin/python bench/wake_bench.py fa $B/out/fa-$tag.json $DP/testing_ambient/dipco_u01_ch1_mmap $DP/validation_ambient/chime6_dev_eval_mmap "$@"
fi
echo exit=$?
