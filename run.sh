#!/usr/bin/env bash
# Run the Owl Cleaner API server on a fixed port for development.
#
# The packaged app spawns its own server on an ephemeral port (PORT=0), so this
# is the only way to curl the API by hand. It serves no UI — the native app is
# the interface.
# Usage:  ./run.sh            (port 4545)
#         PORT=4600 ./run.sh  (custom port)
set -euo pipefail

cd "$(dirname "$0")"
PORT="${PORT:-4545}"

# Kill whatever is holding the port (previous run, stale node).
pids="$(lsof -ti "tcp:${PORT}" || true)"
if [ -n "$pids" ]; then
  echo "Freeing port ${PORT} (killing: ${pids})"
  # shellcheck disable=SC2086
  kill $pids 2>/dev/null || true
  sleep 1
  # still alive? force it
  pids="$(lsof -ti "tcp:${PORT}" || true)"
  [ -n "$pids" ] && kill -9 $pids 2>/dev/null || true
fi

echo "Owl Cleaner API on http://127.0.0.1:${PORT} — API only, the UI is the native app"
echo "  curl -s -H \"x-native-token: \${NATIVE_TOKEN:-dev}\" http://127.0.0.1:${PORT}/api/state | jq ."
exec env PORT="$PORT" NATIVE_TOKEN="${NATIVE_TOKEN:-dev}" node server.js
