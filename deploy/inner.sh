#!/bin/bash
# Inner-Setup-Skript: läuft IM LXC (als root).
# Wird vom Host-Installer via `pct push` hochgeladen und mit `pct exec` ausgeführt.
# Erwartet Umgebungsvariablen: PORT, APP_DIR, REPO_URL, BRANCH, optional APP_REF (SHA/Tag; sonst API-Aufloesung, kein Branch-Fallback)

set -Eeuo pipefail

PORT="${PORT:-8098}"
APP_DIR="${APP_DIR:-/opt/haushaltsbuch}"
REPO_URL="${REPO_URL:-https://github.com/HatchetMan111/HausHaltsBuchServer}"
BRANCH="${BRANCH:-main}"
APP_REF="${APP_REF:-}"
APP_USER="haushaltsbuch"
LOG=/var/log/haushaltsbuch.log

c_info() { printf '\033[1;34s[i]\033[0m %s\n' "$*"; }
c_ok()   { printf '\033[1;32s[OK]\033[0m %s\n' "$*"; }
c_warn() { printf '\033[1;33s[!]\033[0m %s\n' "$*"; }
c_err()  { printf '\033[1;31s[X]\033[0m %s\n' "$*" >&2; }

on_error() {
  local code=$? line=$1
  c_err "Inner-Setup fehlgeschlagen (Exit $code, Zeile $line)."
  c_err "Letzte 40 Zeilen $LOG:"
  tail -n 40 "$LOG" 2>/dev/null >&2 || true
  c_err "Letzte 25 Zeilen des Setup-Outputs (journalctl):"
  journalctl -u haushaltsbuch -n 25 --no-pager >&2 2>/dev/null || true
  exit "$code"
}
trap 'on_error $? $LINENO' ERR

# ---------------------------------------------------------------- Basispakete
c_info "Installiere Basispakete (curl, python3, venv, nginx, …) ..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  curl ca-certificates gnupg lsb-release \
  python3 python3-venv python3-pip \
  nginx sqlite3 logrotate \
  >/dev/null

c_ok "Basispakete installiert."

# System-User fuer den Dienst (statt User=root im systemd-Unit)
id -u "$APP_USER" >/dev/null 2>&1 || \
  useradd --system --home-dir "$APP_DIR" --shell /usr/sbin/nologin "$APP_USER"
mkdir -p "$APP_DIR/data/uploads" "$APP_DIR/data/backups"
touch "$LOG"
chown "$APP_USER:$APP_USER" "$LOG" 2>/dev/null || true
chmod 0640 "$LOG" 2>/dev/null || true

# ---------------------------------------------------------------- Node.js
# Robuster Weg: nodesource-Repo (statt offiziellem Binary-Download).
# Grund: Der Binary-Download von nodejs.org scheitert im CT manchmal (curl/timeouts),
# nodesource läuft über apt und ist zuverlässiger.
if ! command -v node >/dev/null 2>&1 || [ "$(node -v 2>/dev/null | cut -c2- | cut -d. -f1)" -lt 20 ]; then
  c_info "Installiere Node.js 22 via nodesource-Repo ..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq || { c_err "apt-get update (vor NodeSource) fehlgeschlagen – Netz/Mirror pruefen."; exit 1; }
  apt-get install -y -qq ca-certificates curl gnupg >/dev/null || { c_err "ca-certificates/curl/gnupg fehlen – Abbruch."; exit 1; }
  install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
    | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg \
    || { c_err "NodeSource-GPG-Key-Download fehlgeschlagen – Abbruch."; exit 1; }
  [ -s /etc/apt/keyrings/nodesource.gpg ] || { c_err "NodeSource-Keyring leer – Abbruch."; exit 1; }
  actual_fpr="$(gpg --show-keys --with-colons /etc/apt/keyrings/nodesource.gpg 2>/dev/null | awk -F: '$1=="fpr"{print $10; exit}')"
  [ "$actual_fpr" = "6F71F525282841EEDAF851B42F59B5F99B1BE0B4" ] \
    || { c_err "Unerwarteter NodeSource-Key-Fingerprint: ${actual_fpr:-<keiner>} (erwartet 6F71F525282841EEDAF851B42F59B5F99B1BE0B4) – Abbruch."; exit 1; }
  c_ok "NodeSource-Key per Fingerprint verifiziert."
  echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main" \
    > /etc/apt/sources.list.d/nodesource.list
  apt-get update -qq || { c_err "apt-get update mit NodeSource-Repo fehlgeschlagen – Abbruch (kein stiller Weiterlauf)."; exit 1; }
  apt-get install -y -qq nodejs >/dev/null 2>&1 || {
    c_err "Node.js-Installation fehlgeschlagen."
    exit 1
  }
  c_ok "Node.js $(node -v) installiert."
else
  c_ok "Node.js $(node -v) bereits vorhanden."
fi

# ---------------------------------------------------------------- App-Code
# Version pinnen: APP_REF (SHA/Tag) vom Aufrufer, sonst Release-Tag bzw.
# main-HEAD-SHA per API aufloesen – bewusst KEIN Branch-Fallback (Fix #4).
if [ -z "$APP_REF" ]; then
  APP_REF="$(curl -fsSL --max-time 20 https://api.github.com/repos/HatchetMan111/HausHaltsBuchServer/releases/latest 2>/dev/null \
    | grep -o '"tag_name": *"[^"]*"' | head -n1 | cut -d'"' -f4 || true)"
  [ -n "$APP_REF" ] || APP_REF="$(curl -fsSL --max-time 20 https://api.github.com/repos/HatchetMan111/HausHaltsBuchServer/commits/main 2>/dev/null \
    | grep -o '"sha": *"[0-9a-f]\{40\}"' | head -n1 | grep -oE '[0-9a-f]{40}' || true)"
  [ -n "$APP_REF" ] || { c_err "Konnte Upstream-Ref nicht aufloesen (GitHub-API nicht erreichbar/Rate-Limit) – Abbruch statt unpinned '$BRANCH'."; exit 1; }
fi
c_info "Lade App-Code von GitHub (Ref $APP_REF) ..."
mkdir -p "$APP_DIR"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
curl -fsSL --retry 3 "${REPO_URL%.git}/archive/$APP_REF.tar.gz" -o "$TMP/app.tar.gz"
c_info "Tarball SHA256 (Ref $APP_REF): $(sha256sum "$TMP/app.tar.gz" | awk '{print $1}')"
tar -xzf "$TMP/app.tar.gz" -C "$TMP"
SRC="$(find "$TMP" -mindepth 1 -maxdepth 1 -type d | head -n1)"

# DB-Backup VOR dem Codewechsel (SQLite-konsistent); Fehler = harter Abbruch
if [ -f "$APP_DIR/data/haushaltsbuch.db" ]; then
  mkdir -p "$APP_DIR/data/backups"
  bk="$APP_DIR/data/backups/haushaltsbuch-$(date +%Y%m%d-%H%M%S).db"
  sqlite3 "$APP_DIR/data/haushaltsbuch.db" ".backup $bk" || { c_err "DB-Backup nach $bk fehlgeschlagen – Abbruch vor dem Codewechsel."; exit 1; }
  c_ok "DB-Backup: $bk"
fi

# Bestandsupdate: altes Verzeichnis als Rollback wegschieben
# (Bedingung NICHT auf $APP_DIR selbst: das wurde oben angelegt und waere immer wahr)
if [ -d "$APP_DIR/backend" ] || [ -d "$APP_DIR/frontend" ]; then
  c_info "Bestehende Installation gefunden – Update-Modus."
  rm -rf "$APP_DIR/app.old" 2>/dev/null || true
  mkdir -p "$APP_DIR/app.old"
  for item in backend frontend deploy; do
    [ -e "$APP_DIR/$item" ] && mv "$APP_DIR/$item" "$APP_DIR/app.old/" || true
  done
fi

cp -a "$SRC/backend" "$APP_DIR/backend"
cp -a "$SRC/frontend" "$APP_DIR/frontend"
cp -a "$SRC/deploy" "$APP_DIR/deploy"
rm -rf "$TMP"
c_ok "App-Code unter $APP_DIR."

# ---------------------------------------------------------------- Python-Backend
c_info "Erstelle Python-vEnv und installiere Abhängigkeiten ..."
[ -d "$APP_DIR/venv" ] || python3 -m venv "$APP_DIR/venv"
"$APP_DIR/venv/bin/pip" install --quiet --upgrade pip
"$APP_DIR/venv/bin/pip" install --quiet -r "$APP_DIR/backend/requirements.txt"
c_ok "Python-Abhängigkeiten installiert."

# ---------------------------------------------------------------- React-Build
c_info "Baue React-Frontend (vite) ..."
cd "$APP_DIR/frontend"
# Immer frisch aus dem Lockfile bauen (kein stale node_modules bei Updates)
if [ -f package-lock.json ]; then
  npm ci --no-audit --no-fund --loglevel=error
else
  npm install --no-audit --no-fund --loglevel=error
fi
npm run build
rm -rf "$APP_DIR/static"
mkdir -p "$APP_DIR/static"
cp -a "$APP_DIR/frontend/dist/." "$APP_DIR/static/"
c_ok "Frontend gebaut und nach $APP_DIR/static kopiert."

# ---------------------------------------------------------------- nginx-Konfig
c_info "Schreibe nginx-Konfiguration (Port $PORT) ..."
cat > /etc/nginx/sites-available/haushaltsbuch <<NGINXEOF
server {
    listen ${PORT} default_server;
    listen [::]:${PORT} default_server;
    server_name _;

    client_max_body_size 25m;

    access_log /var/log/nginx/haushaltsbuch_access.log;
    error_log  /var/log/nginx/haushaltsbuch_error.log;

    location /api/ {
        proxy_pass http://127.0.0.1:8099;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 300s;
    }

    location /assets/ {
        alias ${APP_DIR}/static/assets/;
        expires 30d;
        add_header Cache-Control "public, immutable";
    }

    location / {
        root ${APP_DIR}/static;
        try_files \$uri \$uri/ /index.html;
    }
}
NGINXEOF
ln -sf /etc/nginx/sites-available/haushaltsbuch /etc/nginx/sites-enabled/haushaltsbuch
rm -f /etc/nginx/sites-enabled/default
chown -R "$APP_USER:$APP_USER" "$APP_DIR/backend" "$APP_DIR/venv" "$APP_DIR/static" "$APP_DIR/data"
chmod 0755 "$APP_DIR" "$APP_DIR/static"
nginx -t
systemctl enable nginx >/dev/null 2>&1 || true
systemctl restart nginx

# ---------------------------------------------------------------- systemd
c_info "Schreibe systemd-Unit ..."
cat > /etc/systemd/system/haushaltsbuch.service <<UNITEOF
[Unit]
Description=Haushaltsbuch (FastAPI + React, lokal)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
WorkingDirectory=${APP_DIR}/backend
Environment=HAUSHALTSBUCH_APP_DIR=${APP_DIR}
Environment=HAUSHALTSBUCH_DATA_DIR=${APP_DIR}/data
Environment=HAUSHALTSBUCH_DB=${APP_DIR}/data/haushaltsbuch.db
Environment=HAUSHALTSBUCH_PORT=8099
ExecStart=${APP_DIR}/venv/bin/python -m uvicorn app.main:app --host 127.0.0.1 --port 8099
Restart=always
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
StandardOutput=append:${LOG}
StandardError=append:${LOG}

[Install]
WantedBy=multi-user.target
UNITEOF

systemctl daemon-reload
systemctl enable haushaltsbuch >/dev/null 2>&1 || true
systemctl restart haushaltsbuch

# ---------------------------------------------------------------- Logrotate
cat > /etc/logrotate.d/haushaltsbuch <<'LOGEOF'
/var/log/haushaltsbuch.log {
    weekly
    rotate 8
    compress
    missingok
    notifempty
    copytruncate
}
LOGEOF

# ---------------------------------------------------------------- Datenverzeichnis
mkdir -p "$APP_DIR/data/uploads"
touch "$LOG"

c_info "Warte auf API ..."
for i in $(seq 1 30); do
  if curl -fsS "http://127.0.0.1:8099/api/health" >/dev/null 2>&1; then
    c_ok "API antwortet."
    break
  fi
  sleep 1
  [ "$i" -eq 30 ] && { c_err "API antwortet nicht nach 30s."; journalctl -u haushaltsbuch -n 40 --no-pager >&2; exit 1; }
done

printf '%s\n' "$APP_REF" > "$APP_DIR/.installed-ref"
c_ok "Inner-Setup abgeschlossen (Ref $APP_REF)."