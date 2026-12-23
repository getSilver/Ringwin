#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# -ne 3 || ( $1 != prepare && $1 != run ) ]]; then
    echo "Usage: bash $0 {prepare|run} STATE_DIRECTORY UI_DIST_DIRECTORY" >&2
    exit 2
fi

action=$1
state=$(realpath -m -- "$2")
ui=$(realpath -- "$3")/index.html
if [[ ! -f "$ui" || ! -d "${ui%/*}/assets" ]]; then
    echo "Expected RingwinUi build output at ${ui%/*}" >&2
    exit 2
fi

cd -- "$(dirname -- "$0")/.."
python="$state/.venv/bin/python"
bin="$PWD/zig-out/bin"

if [[ $action == prepare ]]; then
    expected_zig=$(tr -d '\r\n' < .zig-version)
    actual_zig=$(zig version)
    if [[ $actual_zig != "$expected_zig" ]]; then
        echo "Expected Zig $expected_zig, found $actual_zig" >&2
        exit 2
    fi

    mkdir -p -- "$state" "$bin"
    python3 -m venv "$state/.venv"
    "$python" -m pip install 'websockets>=15,<16'
    "$python" tools/zig-entry.py build-exe src/runtime/scanner_market_node.zig \
        -O ReleaseSafe --stack 536870912 "-femit-bin=$bin/ringwin-scanner-market"
    "$python" tools/zig-entry.py build-exe src/testing/integration/control_projection_probe.zig \
        -O ReleaseSafe --stack 536870912 "-femit-bin=$bin/ringwin-control-projection"
    exit 0
fi

if [[ ! -x "$python" || ! -x "$bin/ringwin-scanner-market" || ! -x "$bin/ringwin-control-projection" ]]; then
    echo "Run prepare before starting the scanner" >&2
    exit 2
fi

# The native workers inherit the stack limit from the Web process.
ulimit -S -s 524288
exec "$python" python/control_plane_node.py --directory "$state" --ui "$ui" --port 8765
