#!/usr/bin/env bash
# Train hey_diggi v2 (the v1 recipe plus room talk from generate_babble.sh and Thai
# voices) on vit under the shared GPU lock; output trained_models/hey_diggi_v2.
set -euo pipefail
WW=/var/lib/wakeword; cd $WW
export MODEL=${MODEL:-hey_diggi_v2} FTAG=_bab POS="positives_hey positives_hey_ctx" NEG=${NEG:-babble_neg}
export BG_EXTRA="babble_16k" BG_P=0.95 BG_MIN_SNR=-5 BG_MAX_SNR=10
export STEPS=${STEPS:-40000} NEG_CW=${NEG_CW:-20} GPU_MB=6000
exec flock /var/lib/dub-bench/gpu.lock bash $WW/train.sh
