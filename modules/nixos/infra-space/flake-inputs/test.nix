# flake-inputs.py with a store, repository and sources of its own: what main
# locks is fetched, rooted and survives a collection; an evaluation in an
# empty store then works from a cache of it although the sources are gone
# (and fails without). A source that is gone costs only its own input, which
# comes back from a cache; the run fails only after 12 h without it. Roots
# are registered again after a day; an input main dropped goes after 7
# days, not before. A link the host does not keep is told.
{ pkgs }:
pkgs.runCommand "flake-inputs-test"
  {
    nativeBuildInputs = [
      pkgs.git
      pkgs.nix
      pkgs.python3Minimal
      pkgs.jq
    ];
    script = ./flake-inputs.py;
  }
  ''
    set +e -uo pipefail
    fail() { echo "FAIL: $*"; exit 1; }
    export HOME=$PWD/home GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    export NIX_STORE_DIR=$PWD/s/store NIX_STATE_DIR=$PWD/s/var NIX_LOG_DIR=$PWD/s/log NIX_CONF_DIR=$PWD/s/etc
    export NIX_REMOTE= NIX_CONFIG="experimental-features = nix-command flakes
    flake-registry = $PWD/registry.json
    substituters =
    # (nix turns this off by itself when it finds no network)
    substitute = true
    require-sigs = false
    build-users-group ="
    mkdir -p home s/store s/etc
    echo '{"flakes":[],"version":2}' > registry.json
    nix-store --init 2>/dev/null
    empty_store() { chmod -R u+w s/store s/var; rm -rf s/store s/var home/.cache; mkdir s/store; nix-store --init 2>/dev/null; }

    for i in a b; do
      git init -q -b main src-$i
      echo "{ outputs = _: { v = \"$i\"; }; }" > src-$i/flake.nix
      git -C src-$i add -A; git -C src-$i commit -qm x
    done
    git init -q --bare -b main up.git
    git clone -q up.git repo 2>/dev/null
    lock() { # INPUT...: main locks these
      { echo '{'; for i in "$@"; do echo "inputs.$i.url = \"git+file://$PWD/src-$i\";"; done
        echo "outputs = i: { v = builtins.concatStringsSep \"\" (map (n: i.\''${n}.v) [ $(printf '"%s" ' "$@") ]); }; }"; } > repo/flake.nix
      git -C repo add -A; nix flake lock "$PWD"/repo 2>/dev/null || fail "nix flake lock"
      git -C repo add -A; git -C repo commit -qm "$*"; git -C repo push -q origin HEAD:main
    }
    keep() { python3 $script repo d > out 2>&1; }
    count() { ls d/gcroots | wc -l; }
    age() { # FIELD SECONDS: that long ago
      jq "map_values(if .$1 then .$1 -= $2 else . end)" d/state.json > s.json && mv s.json d/state.json || fail "no state.json"
    }

    lock a b
    empty_store
    keep || { cat out; fail "the first run"; }
    grep -q "2 of 2 inputs of main kept, 0 older" out && [ "$(count)" = 2 ] || { cat out; fail "not both kept"; }
    nix-store --gc >/dev/null 2>&1
    for l in d/gcroots/*; do nix-store --check-validity "$(readlink $l)" || fail "collected"; done
    echo "ok: main's inputs are fetched and outlive a collection"

    nix copy --to "file://$PWD/cache" $(readlink d/gcroots/*) 2>/dev/null || fail "no cache"
    git clone -q up.git main
    mv src-a gone-a
    empty_store
    ! nix eval --raw "$PWD"/main#v > out 2>&1 || fail "the source is not needed?"
    empty_store
    v=$(nix eval --option substituters "file://$PWD/cache" --raw "$PWD"/main#v 2>out)
    [ "$v" = ab ] || { cat out; fail "no evaluation from the cache"; }
    echo "ok: an evaluation without the source"

    empty_store
    keep || { cat out; fail "fails at once"; }
    grep -q "^a (.*not here" out && grep -q "1 of 2" out || { cat out; fail "the other one is not kept"; }
    age missing 46800
    ! keep || { cat out; fail "a missing input is never told"; }
    grep -q "^flake-inputs: missing .*: a;" out || { cat out; fail "does not name it"; }
    keep || { cat out; fail "told twice on one day"; }
    NIX_CONFIG="$NIX_CONFIG
    substituters = file://$PWD/cache" keep || { cat out; fail "not from the cache"; }
    grep -q "2 of 2" out || { cat out; fail "not from the cache"; }
    echo "ok: a dead source costs its own input only, a cache brings it back"

    before=$(stat -c %Y d/gcroots/* | sort -n | tail -n 1); sleep 1.1
    keep; [ "$(stat -c %Y d/gcroots/* | sort -n | tail -n 1)" = "$before" ] || fail "registered every time"
    age registered 90000
    keep; [ "$(stat -c %Y d/gcroots/* | sort -n | head -n 1)" -gt "$before" ] || fail "not registered again after a day"
    echo "ok: registered again every day"

    lock b
    keep; grep -q "1 of 1 inputs of main kept, 1 older" out && [ "$(count)" = 2 ] || { cat out; fail "dropped at once"; }
    age needed 691200
    keep; [ "$(count)" = 1 ] && grep -q "0 older" out || { cat out; fail "never dropped"; }
    echo "ok: an old input is let go"

    link=$(ls d/gcroots)
    echo "[{\"path\":\"$PWD/d/gcroots/$link\",\"status\":\"not kept: over the share\"}]" > links.json
    ! python3 $script repo d links.json > out 2>&1 && grep -q "over the share" out || { cat out; fail "a link the host refuses counts as kept"; }
    sed -i 's/not kept: over the share/kept, not counted yet/' links.json
    age told_refused 90000
    python3 $script repo d links.json > out 2>&1 || { cat out; fail "a link not counted yet is told"; }
    echo '{"x":null}' > d/state.json
    keep || { cat out; fail "a broken state.json ends every run"; }
    echo "ok: a refused link, a broken state"
    touch $out
  ''
