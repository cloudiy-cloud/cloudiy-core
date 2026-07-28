#!/usr/bin/env bash
#
# Put a Cloudiy network ONLINE behind a public HTTPS URL, so the deployed web
# app (e.g. https://cloudiy-cloud.vercel.app) can talk to it via ?gw=<url>.
#
# It starts, all wired to share one CLOUDIY_DIRECTORY:
#   1) a directory node      (discovery registry, stable ID across restarts)
#   2) the CloudiyOS gateway (cloudiy gateway, serves /api/* on 127.0.0.1:4600)
#   3) a cloudflared tunnel  (127.0.0.1:4600 -> a public https URL)
# and prints the exact link to open the deployed app against this network.
#
# Providers (your Mac, a Linux+NVIDIA box) then announce to the SAME directory:
#   CLOUDIY_DIRECTORY=<printed id> cloudiy share --share-cpu 4 --share-memory-mb 4096 --no-gpu --price-usdc-per-hour 0.10
#
# Run SHARE=1 to also share THIS machine.  Ctrl+C stops everything.
#
# SECURITY: the gateway exposes /api/vm/* and a /api/shell WebSocket. A quick
# tunnel URL is random but PUBLIC. The --allowed-origin list passed below stops
# an arbitrary *website* from driving this gateway through a visitor's browser,
# but it is NOT authentication: a request with no Origin header (curl, a script)
# is allowed by design, so anyone who learns the URL can call these endpoints.
# Treat the URL as a secret, do not leave this running unattended, and for
# anything permanent use a NAMED cloudflared tunnel + a firewall.
set -uo pipefail
cd "$(dirname "$0")/.."

# Pick a cloudiy binary that can actually do what this script needs. THIS REPO'S
# build is tried first: the script is run from a checkout to exercise this code,
# and whatever is installed on PATH is usually an older release. The test is a
# capability, not a version number — --allowed-origin is the flag that matters
# here, and without it the gateway 403s behind the tunnel this script creates.
CLOUDIY=""; STALE=""
for c in "./target/release/cloudiy" "$(command -v cloudiy 2>/dev/null || true)"; do
  { [ -n "$c" ] && [ -x "$c" ]; } || continue
  if "$c" gateway --help 2>/dev/null | grep -q -- "--allowed-origin"; then CLOUDIY="$c"; break; fi
  [ -z "$STALE" ] && STALE="$c"
done
if [ -z "$CLOUDIY" ]; then
  if [ -n "$STALE" ]; then
    echo "$STALE ($("$STALE" --version 2>/dev/null)) has no --allowed-origin, so the" >&2
    echo "gateway would reject every request coming through the tunnel." >&2
  else
    echo "cloudiy not found." >&2
  fi
  echo "Build the current code:  cargo build --release -p cloudiy" >&2
  exit 1
fi
echo "-> using $CLOUDIY ($("$CLOUDIY" --version 2>/dev/null))"
command -v cloudflared >/dev/null 2>&1 || { echo "cloudflared not found. Install it: https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/"; exit 1; }

WEB_APP="${WEB_APP:-https://cloudiy-cloud.vercel.app}"
SHARE_CPU="${SHARE_CPU:-4}"; SHARE_MEM_MB="${SHARE_MEM_MB:-4096}"; PRICE="${PRICE:-0.10}"; GPU_ARGS="${GPU_ARGS:---no-gpu}"

LOG=$(mktemp -d)
DIR_PID=""; OS_PID=""; CF_PID=""; SHARE_PID=""
cleanup() { echo; echo "Stopping..."; kill "$DIR_PID" "$OS_PID" "$CF_PID" "$SHARE_PID" 2>/dev/null || true; }
trap cleanup EXIT INT TERM

if command -v lsof >/dev/null 2>&1 && lsof -ti :4600 >/dev/null 2>&1; then
  echo "Port 4600 in use — stopping the old gateway."; lsof -ti :4600 | xargs kill 2>/dev/null || true; sleep 1
fi

# 1) directory
echo "-> directory node..."
"$CLOUDIY" directory > "$LOG/dir.log" 2>&1 & DIR_PID=$!
DIRID=""
for _ in $(seq 1 30); do
  DIRID=$(grep -oE "Directory ID: [0-9a-f]+" "$LOG/dir.log" 2>/dev/null | head -1 | awk '{print $3}')
  if [ -n "$DIRID" ]; then break; fi; sleep 0.5
done
if [ -z "$DIRID" ]; then echo "directory failed:"; cat "$LOG/dir.log"; exit 1; fi
export CLOUDIY_DIRECTORY="$DIRID"

# 2) public HTTPS tunnel — started BEFORE the gateway on purpose. The gateway
# has to be told the public origin it will be reached under: without
# --allowed-origin it stays loopback-only and answers 403 to everything arriving
# through the tunnel, because cloudflared preserves the non-loopback Host.
# cloudflared prints its URL as soon as it registers, before anything is
# listening on 4600, so this ordering costs nothing.
echo "-> cloudflared tunnel..."
cloudflared tunnel --url http://127.0.0.1:4600 --no-autoupdate > "$LOG/cf.log" 2>&1 & CF_PID=$!
PUB=""
for _ in $(seq 1 40); do
  PUB=$(grep -oE "https://[a-z0-9-]+\.trycloudflare\.com" "$LOG/cf.log" 2>/dev/null | head -1)
  if [ -n "$PUB" ]; then break; fi; sleep 0.5
done
if [ -z "$PUB" ]; then echo "cloudflared failed to get a URL:"; tail "$LOG/cf.log"; exit 1; fi

# 3) gateway, reachable under the tunnel host and drivable by the deployed app
echo "-> gateway (cloudiy gateway)..."
"$CLOUDIY" gateway --web-dir web --allowed-origin "$PUB" --allowed-origin "$WEB_APP" > "$LOG/os.log" 2>&1 & OS_PID=$!
for _ in $(seq 1 20); do grep -q "gateway on" "$LOG/os.log" 2>/dev/null && break; sleep 0.3; done

# 3b) optionally share this machine too
if [ "${SHARE:-0}" = "1" ]; then
  echo "-> sharing this machine ($SHARE_CPU vCPU, $SHARE_MEM_MB MB, \$$PRICE/h)..."
  "$CLOUDIY" share --share-cpu "$SHARE_CPU" --share-memory-mb "$SHARE_MEM_MB" $GPU_ARGS --price-usdc-per-hour "$PRICE" > "$LOG/share.log" 2>&1 & SHARE_PID=$!
fi

echo
echo "============================================================"
echo " Cloudiy is ONLINE."
echo "   Public gateway : $PUB"
echo "   Directory ID   : $DIRID"
echo
echo "   Open the deployed app against it:"
echo "     ${WEB_APP}/os.html?gw=${PUB}"
echo
echo "   Point a provider (your Mac / a GPU box) at this directory:"
echo "     CLOUDIY_DIRECTORY=$DIRID cloudiy share --share-cpu 4 --share-memory-mb 4096 --no-gpu --price-usdc-per-hour 0.10"
echo
echo "   Logs: $LOG   ·   Ctrl+C to stop everything (or ./deploy/stop-public.sh)."
echo "============================================================"
wait "$CF_PID"
