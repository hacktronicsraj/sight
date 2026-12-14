#!/bin/zsh
# Start the LFM3 sidecar and sightd in the foreground (Ctrl-C stops both).
set -e
ROOT=${0:A:h:h}
cd $ROOT/sightd && swift build -c release >/dev/null
cd $ROOT/sidecar && uv run python server.py &
SIDECAR=$!
trap "kill $SIDECAR 2>/dev/null" EXIT INT TERM
until curl -sf 127.0.0.1:${SIGHT_VLM_PORT:-7879}/health >/dev/null; do sleep 1; done
echo "sidecar up"
exec $ROOT/sightd/.build/release/sightd serve ${SIGHT_PORT:-7878}
