#!/usr/bin/env bash
# Cloudiy VPS setup — brings up the always-on infra on ONE box:
#   • cloudiy directory  (P2P provider registry; reachable by its Directory ID)
#   • cloudiy gateway         (browser↔P2P gateway; HTTP/WS on 127.0.0.1:4600)
#   • cloudflared         (optional Cloudflare Tunnel → gateway.<domain> over HTTPS)
#
# Target: a fresh systemd Linux VM (Oracle Free Tier Ampere/AMD, or any distro).
# Self-contained: scp just this file and run it — it needs nothing from the repo.
#
#   sudo bash vps-setup.sh
#   # optionally, to also install the Cloudflare Tunnel connector as a service:
#   sudo CF_TUNNEL_TOKEN="<token from the Cloudflare dashboard>" bash vps-setup.sh
#   # to reproduce an existing Directory ID (e.g. rebuilding the box), pass its key:
#   sudo CLOUDIY_DIRECTORY_KEY="<64 hex chars>" bash vps-setup.sh
#   # to serve the gateway through a tunnel, list the public origins it answers under:
#   sudo CLOUDIY_ALLOWED_ORIGIN="https://gateway.example.com,https://app.example.com" bash vps-setup.sh
#
# Without CLOUDIY_ALLOWED_ORIGIN the gateway stays loopback-only and returns 403
# to every request arriving through a tunnel (cloudflared preserves the original,
# non-loopback Host). The directory is unaffected — it is pure P2P and never
# speaks HTTP.
set -euo pipefail

BIN=/usr/local/bin/cloudiy
GATEWAY_BIND="127.0.0.1:4600"
CLOUDIY_HOME=/var/lib/cloudiy

[ "$(id -u)" -eq 0 ] || { echo "run as root:  sudo bash $0" >&2; exit 1; }

log() { echo "==> $*"; }

# ---- 1. install the cloudiy binary (no Rust needed) ----------------------
log "installing cloudiy to /usr/local/bin"
CLOUDIY_INSTALL_DIR=/usr/local/bin sh -c 'curl -fsSL https://cloudiy.cloud/install.sh | sh'
# The published binaries are dynamically linked against glibc and built on
# ubuntu-latest, so they refuse to start on a host whose glibc is older than the
# build runner's. That failure otherwise surfaces as a bare loader error.
if ! "$BIN" --version; then
  echo >&2
  echo "!! the cloudiy binary would not run on this host." >&2
  echo "   If the error above mentions GLIBC, this distro is too old for the" >&2
  echo "   published build. Reinstall the VM with a newer one (Ubuntu 24.04+," >&2
  echo "   Debian 13+, AlmaLinux/Rocky 10+) and re-run this script." >&2
  echo "   Host glibc: $(ldd --version 2>/dev/null | head -1)" >&2
  exit 1
fi

# ---- 2. dedicated user + persistent home (holds directory.key!) ----------
if ! id -u cloudiy >/dev/null 2>&1; then
  useradd --system --create-home --home-dir "$CLOUDIY_HOME" --shell /usr/sbin/nologin cloudiy
fi
install -d -o cloudiy -g cloudiy "$CLOUDIY_HOME/.config/cloudiy"
install -d /etc/cloudiy

# ---- 2b. directory key as a managed secret (portable Directory ID) -------
# The Directory ID is derived from this key. Keeping the key in an env file the
# operator controls (instead of a 0600 file inside cloudiy's home) makes the ID
# reproducible on any host — the "backup" is just this 64-hex string.
DIR_KEY_ENV=/etc/cloudiy/directory.env
if [ -n "${CLOUDIY_DIRECTORY_KEY:-}" ]; then
  DIR_KEY="$CLOUDIY_DIRECTORY_KEY"                       # operator-supplied → reproduce an existing ID
elif [ -f "$DIR_KEY_ENV" ] && grep -q '^CLOUDIY_DIRECTORY_KEY=' "$DIR_KEY_ENV"; then
  DIR_KEY="$(grep '^CLOUDIY_DIRECTORY_KEY=' "$DIR_KEY_ENV" | head -1 | cut -d= -f2)"  # already provisioned
else
  DIR_KEY="$(openssl rand -hex 32)"                      # first run → generate
fi
umask 077
printf 'CLOUDIY_DIRECTORY_KEY=%s\nRUST_LOG=info\n' "$DIR_KEY" > "$DIR_KEY_ENV"
chmod 600 "$DIR_KEY_ENV"

# ---- 3. systemd units ----------------------------------------------------
log "writing systemd units"
cat > /etc/systemd/system/cloudiy-directory.service <<UNIT
[Unit]
Description=Cloudiy directory (P2P provider registry)
After=network-online.target
Wants=network-online.target

[Service]
User=cloudiy
Environment=HOME=$CLOUDIY_HOME
EnvironmentFile=$DIR_KEY_ENV
ExecStart=$BIN directory
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT

cat > /etc/systemd/system/cloudiy-gateway.service <<UNIT
[Unit]
Description=Cloudiy gateway (browser<->P2P bridge)
After=network-online.target cloudiy-directory.service
Wants=network-online.target

[Service]
User=cloudiy
Environment=HOME=$CLOUDIY_HOME
Environment=RUST_LOG=info
# CLOUDIY_DIRECTORY is written here after the directory reports its id:
EnvironmentFile=-/etc/cloudiy/gateway.env
ExecStart=$BIN gateway --bind $GATEWAY_BIND
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload

# ---- 4. start the directory, capture its stable Directory ID -------------
log "starting directory"
# restart, not just enable --now: on a re-run with a different
# CLOUDIY_DIRECTORY_KEY the unit is already up and would keep the old identity.
systemctl enable cloudiy-directory
systemctl restart cloudiy-directory
DIR_ID=""
for _ in $(seq 1 30); do
  DIR_ID=$(journalctl -u cloudiy-directory -o cat --no-pager 2>/dev/null \
           | grep -oE "Directory ID: [a-f0-9]{64}" | awk '{print $3}' | tail -1 || true)
  [ -n "$DIR_ID" ] && break
  sleep 1
done
[ -n "$DIR_ID" ] || { echo "!! could not read Directory ID — check: journalctl -u cloudiy-directory" >&2; exit 1; }

# ---- 5. point the gateway at that directory, start it -------------------
# Public origins the gateway answers under. Same precedence as the directory
# key: operator-supplied wins, otherwise keep what a previous run provisioned,
# otherwise none (loopback-only).
GW_ENV=/etc/cloudiy/gateway.env
if [ -n "${CLOUDIY_ALLOWED_ORIGIN:-}" ]; then
  ALLOWED="$CLOUDIY_ALLOWED_ORIGIN"
elif [ -f "$GW_ENV" ] && grep -q '^CLOUDIY_ALLOWED_ORIGIN=' "$GW_ENV"; then
  ALLOWED="$(grep '^CLOUDIY_ALLOWED_ORIGIN=' "$GW_ENV" | head -1 | cut -d= -f2-)"
else
  ALLOWED=""
fi

log "starting gateway (directory=$DIR_ID)"
{
  printf 'CLOUDIY_DIRECTORY=%s\nRUST_LOG=info\n' "$DIR_ID"
  if [ -n "$ALLOWED" ]; then printf 'CLOUDIY_ALLOWED_ORIGIN=%s\n' "$ALLOWED"; fi
} > "$GW_ENV"
# enable --now does NOT restart an already-running unit, so a re-run (adding the
# tunnel token or the allowed origins) would otherwise keep the stale env.
systemctl enable cloudiy-gateway
systemctl restart cloudiy-gateway

# ---- 6. cloudflared (optional) -----------------------------------------
if [ -n "${CF_TUNNEL_TOKEN:-}" ]; then
  log "installing cloudflared connector"
  arch=$(uname -m); case "$arch" in aarch64|arm64) cfa=arm64;; x86_64|amd64) cfa=amd64;; *) cfa="";; esac
  if [ -n "$cfa" ] && [ ! -x /usr/local/bin/cloudflared ]; then
    curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$cfa" -o /usr/local/bin/cloudflared
    chmod +x /usr/local/bin/cloudflared
  fi
  /usr/local/bin/cloudflared service install "$CF_TUNNEL_TOKEN"
fi

# ---- 7. summary ---------------------------------------------------------
cat <<SUMMARY

============================================================
  Cloudiy infra is up.

  Directory ID:  $DIR_ID
  Gateway:       http://$GATEWAY_BIND   (expose via Cloudflare Tunnel)
  Allowed origins: ${ALLOWED:-<none — loopback only>}

  Status:   systemctl status cloudiy-directory cloudiy-gateway
  Logs:     journalctl -u cloudiy-directory -f

  >> BACK UP THIS KEY <<  (it IS the Directory ID; losing it breaks every
  provider/consumer pointing at the old id). Save this line in your vault:

     CLOUDIY_DIRECTORY_KEY=$DIR_KEY

  To reproduce this exact Directory ID on any host, run the setup with:
     sudo CLOUDIY_DIRECTORY_KEY=$DIR_KEY bash vps-setup.sh

  Next:
   1. Cloudflare dashboard → Zero Trust → Networks → Tunnels → Create.
      Public hostname:  gateway.<your-domain>  →  http://localhost:4600
      Copy the token, then:  sudo cloudflared service install <TOKEN>
      (or re-run this script with CF_TUNNEL_TOKEN=<TOKEN>).
      Then re-run with the public origins, or the tunnel gets 403 on every
      request (the gateway only trusts loopback until it is told otherwise):
        sudo CLOUDIY_ALLOWED_ORIGIN="https://gateway.<your-domain>,<web-app-url>" bash vps-setup.sh
      Verify:  curl https://gateway.<your-domain>/api/id
   2. Bake the Directory ID into releases for zero-config discovery:
      set repo secret / build env  CLOUDIY_DEFAULT_DIRECTORY=$DIR_ID
   3. Test discovery:
      provider:  CLOUDIY_DIRECTORY=$DIR_ID cloudiy share
      consumer:  cloudiy run --via $DIR_ID --kernel vector_add --data "1,2,3,4;5,6,7,8"
============================================================
SUMMARY
