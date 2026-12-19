#!/usr/bin/env bash
# usage: py.sh <script.py> [args...]: one of this directory's scripts with
# the GC-rooted Python that has aioesphomeapi (./env.sh), e.g.
#   /root/vpe-build/py.sh bootlog.py 90 --press
#   /root/vpe-build/py.sh vpe_vol.py get
#   /root/vpe-build/py.sh vpe.py addr
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
# shellcheck source=env.sh
. "$here/env.sh"
vpe_env
script=$1
shift
exec "$VPE_DIR/py-env/bin/python3" "$here/$script" "$@"
