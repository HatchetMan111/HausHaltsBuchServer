#!/bin/bash
# =============================================================================
#  Haushaltsbuch (HatchetMan111/HausHaltsBuchServer) – Proxmox-LXC-Installer
# =============================================================================
#  Erstellt einen UNPRIVILEGIERTEN LXC (Debian 13, Fallback 12) mit:
#    React/Vite-Frontend (Build im CT) + FastAPI/SQLite-Backend + nginx
#    Browser -> nginx :8098 -> FastAPI 127.0.0.1:8099, SQLite in /opt/haushaltsbuch/data
#
#  WICHTIG ZUERST:
#    * Vor dem Ausfuehren auf dem Host ein Backup/Snapshot machen
#      (z. B. Datacenter -> Backup oder `vzdump`/`pct snapshot`).
#    * Die App hat KEINE eigene Authentifizierung und KEIN Passwort.
#      Nur im LAN/VLAN betreiben, NICHT ins Internet exponieren.
#      (Optional setzt dieses Skript ein CT-root-Passwort fuer SSH/Konsole.)
#    * Das Skript laedt Code ausschliesslich vom offiziellen Upstream
#      github.com/HatchetMan111/HausHaltsBuchServer (keine Spiegel).
#      Es existieren dort keine Releases/Tags (Stand 2026-12-14), daher wird
#      der aktuelle main-HEAD als SHA gepinnt und dokumentiert.
#
#  Aufruf (stdin bleibt Terminal -> interaktive Abfragen moeglich):
#    bash haushaltsbuch-lxc-installer.sh                      (lokale Datei)
#    bash -c "$(curl -fsSL https://DEINE-URL/haushaltsbuch-lxc-installer.sh)"
#
#  Optionen (nicht-interaktiv / fuer Skripte):
#    --id N --hostname NAME --cores N --memory MB --disk GB
#    --storage NAME --bridge vmbr0 --dhcp|--static-ip CIDR --gateway IP
#    --nameserver "IP [IP...]" --privileged --password PW
#    --update | --status | --uninstall | --yes | --help
#  Ohne Optionen und mit Terminal erscheint ein Menue:
#    1) Installieren  2) Update  3) Status  4) Deinstallieren  0) Abbruch
# =============================================================================

set -Eeuo pipefail

APP_NAME="Haushaltsbuch"
APP_ID="haushaltsbuch"
REPO_URL="https://github.com/HatchetMan111/HausHaltsBuchServer"
REPO_API="https://api.github.com/repos/HatchetMan111/HausHaltsBuchServer"
WEB_PORT=8098
APP_PORT=8099
APP_DIR="/opt/haushaltsbuch"

# Defaults (ueber Prompt/Flags aenderbar)
CT_HOSTNAME="haushaltsbuch"
CORES=2
MEMORY=2048
DISK=8
STORAGE=""
BRIDGE="vmbr0"
NET_MODE="dhcp"          # dhcp | static
STATIC_IP=""
GATEWAY=""
NAMESERVER=""
UNPRIVILEGED=1
CT_PASSWORD=""
FORCE_ID=""
MODE=""                  # install|update|status|uninstall (leer = Menue/Default)
ASSUME_YES=0
FLAGS_GIVEN=0

if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'
else
  C_RESET=""; C_BOLD=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""
fi
info(){ printf '%s[i]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok(){ printf '%s[OK]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn(){ printf '%s[!]%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
err(){ printf '%s[X]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
header(){ printf '\n%s%s%s\n' "$C_BOLD" "$*" "$C_RESET"; }
die(){ err "$*"; exit 1; }

# Host-Cleanup + Resume-Hinweis (Fix #1): Temp-Dateien entfernen; wenn nach
# `pct create` etwas schiefgeht, dem Nutzer den idempotenten Resume-Weg nennen
# statt ihn mit einem halbfertigen CT allein zu lassen.
INNER_TMP=""
CREATED_CT_ID=""
ROOT_PW_SET=0
cleanup_host(){
  local rc=$? self="${0:-haushaltsbuch-lxc-installer.sh}"
  case "$self" in -*) self="haushaltsbuch-lxc-installer.sh" ;; esac
  if [ -n "${INNER_TMP:-}" ]; then rm -f "$INNER_TMP" 2>/dev/null || true; fi
  if [ "$rc" -ne 0 ] && [ -n "${CREATED_CT_ID:-}" ]; then
    err "Container $CREATED_CT_ID wurde angelegt, aber das Setup ist nicht fertig (Exit $rc)."
    err "Resume (idempotent, DB bleibt erhalten): bash $self --update --id $CREATED_CT_ID"
    err "Diagnose: pct exec $CREATED_CT_ID -- journalctl -u haushaltsbuch -n 100 --no-pager"
  fi
  exit "$rc"
}
trap cleanup_host EXIT
exec 9>/var/lock/haushaltsbuch-installer.lock
flock -n 9 || die "Ein anderer haushaltsbuch-Installer laeuft bereits (Lock /var/lock/haushaltsbuch-installer.lock)."

is_tty(){ [ -t 0 ] || { [ -r /dev/tty ] && ( : < /dev/tty ) 2>/dev/null; }; }
interactive(){ [ "$ASSUME_YES" -eq 0 ] && is_tty; }

# Interaktive Abfrage mit Default; liest von /dev/tty (funktioniert auch,
# wenn stdin aus `curl | bash` vorbesetzt ist). $3 = Validator-Funktion (optional).
ask(){
  local var="$1" prompt="$2" def="${3:-}" validator="${4:-}" ans="" tries=0
  if ! interactive; then printf -v "$var" '%s' "$def"; return 0; fi
  while :; do
    printf '%s [%s]: ' "$prompt" "$def" > /dev/tty
    IFS= read -r ans < /dev/tty || ans=""
    ans="${ans:-$def}"
    if [ -n "$validator" ] && ! "$validator" "$ans"; then
      tries=$((tries+1)); warn "Ungueltige Eingabe ($tries/5). Bitte erneut versuchen."
      [ "$tries" -ge 5 ] && die "Zu viele fehlerhafte Eingaben – Abbruch."
      continue
    fi
    printf -v "$var" '%s' "$ans"; return 0
  done
}
ask_yesno(){
  local var="$1" prompt="$2" def="${3:-j}" ans=""
  if ! interactive; then printf -v "$var" '%s' "$def"; return 0; fi
  while :; do
    printf '%s [%s]: ' "$prompt" "$def" > /dev/tty
    IFS= read -r ans < /dev/tty || ans=""
    case "${ans:-$def}" in
      j|J|y|Y|ja|Ja|JA) printf -v "$var" '1'; return 0 ;;
      n|N|nein|Nein|NEIN) printf -v "$var" '0'; return 0 ;;
      *) warn "Bitte j oder n eingeben." ;;
    esac
  done
}

# --------------------------------------------------------------- Validierung
v_uint(){ [[ "${1:-}" =~ ^[0-9]+$ ]]; }
v_range(){ local v="$1" min="$2" max="$3"; v_uint "$v" && [ "$v" -ge "$min" ] && [ "$v" -le "$max" ]; }
v_cores(){ v_range "$1" 1 64; }
v_memory(){ v_range "$1" 512 1048576; }
v_disk(){ v_range "$1" 5 2000; }
v_hostname(){ [[ "${1:-}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; }
v_id(){ v_range "$1" 100 999999999; }
v_ip(){
  local ip="$1" o
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS='.' read -ra _o <<<"$ip"
  for o in "${_o[@]}"; do [ "$o" -le 255 ] || return 1; done
}
v_cidr(){
  local cidr="$1" ip pre
  [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || return 1
  ip="${cidr%%/*}"; pre="${cidr##*/}"
  v_ip "$ip" && [ "$pre" -le 32 ]
}
v_bridge(){ [ -n "${1:-}" ] && ip link show "$1" >/dev/null 2>&1; }
v_nameserver(){ # leer oder Liste gueltiger IPs (Komma-/Leerzeichen-getrennt)
  local ns
  [ -z "${1:-}" ] && return 0
  for ns in $(printf '%s' "$1" | tr ',' '\n' | tr ' ' '\n' | grep -v '^$'); do v_ip "$ns" || return 1; done
  return 0
}
v_storage_exists(){ pvesm status 2>/dev/null | awk -v s="$1" 'NR>1 && $1==s && $3=="active"{f=1} END{exit !f}'; }

usage(){
  cat <<EOF
${C_BOLD}$APP_NAME – Proxmox-LXC-Installer${C_RESET}

Menue (ohne Optionen, Terminal): 1 Installieren | 2 Update | 3 Status | 4 Deinstallieren
Optionen:
  --id N --hostname NAME --cores N --memory MB --disk GB
  --storage NAME --bridge vmbr0 --dhcp|--static-ip CIDR --gateway IP --nameserver "IP..."
  --privileged           (WARNUNG: nur wenn noetig; Standard ist unprivileged)
  --password PW          CT-root-Passwort (optional; leer = kein Passwort-Login)
  --update --status --uninstall --yes (keine Prompts) --help

Update spaeter:  dieses Skript mit --update  ODER  im CT: haushaltsbuch-update
Web-UI: http://<CT-IP>:$WEB_PORT   (App ohne Auth – nur LAN/VLAN!)
EOF
}

# ---------------------------------------------------------------- Argumente
# `bash -c "$(wget ...)" --update` legt die erste Option in $0 ab -> Fallback.
if [[ "${0:-}" == -* ]]; then set -- "$0" "$@"; fi
[ "${1:-}" = "--" ] && shift

while [ $# -gt 0 ]; do
  FLAGS_GIVEN=1
  case "$1" in
    --) shift ;;
    --id)        FORCE_ID="${2:?--id braucht einen Wert}"; shift 2 ;;
    --hostname)  CT_HOSTNAME="${2:?--hostname braucht einen Wert}"; shift 2 ;;
    --cores)     CORES="${2:?--cores braucht einen Wert}"; shift 2 ;;
    --memory)    MEMORY="${2:?--memory braucht einen Wert}"; shift 2 ;;
    --disk)      DISK="${2:?--disk braucht einen Wert}"; shift 2 ;;
    --storage)   STORAGE="${2:?--storage braucht einen Wert}"; shift 2 ;;
    --bridge)    BRIDGE="${2:?--bridge braucht einen Wert}"; shift 2 ;;
    --dhcp)      NET_MODE="dhcp"; shift ;;
    --static-ip) NET_MODE="static"; STATIC_IP="${2:?--static-ip braucht CIDR, z. B. 192.168.1.50/24}"; shift 2 ;;
    --gateway)   GATEWAY="${2:?--gateway braucht eine IP}"; shift 2 ;;
    --nameserver) NAMESERVER="${2:?--nameserver braucht IP(s)}"; shift 2 ;;
    --privileged) UNPRIVILEGED=0; shift ;;
    --password)  CT_PASSWORD="${2:?--password braucht einen Wert}"; shift 2 ;;
    --update)    MODE="update"; shift ;;
    --uninstall) MODE="uninstall"; shift ;;
    --status)    MODE="status"; shift ;;
    --yes)       ASSUME_YES=1; shift ;;
    --help|-h)   usage; exit 0 ;;
    *) warn "Unbekannte Option: $1"; usage; exit 1 ;;
  esac
done

# Nicht-interaktive Modus-/Werte-Fruehvalidierung (auch ohne pct testbar)
v_cores "$CORES"       || die "Ungueltige --cores ($CORES): 1-64 erwartet."
v_memory "$MEMORY"     || die "Ungueltiges --memory ($MEMORY): 512-1048576 MB erwartet."
v_disk "$DISK"         || die "Ungueltiges --disk ($DISK): 5-2000 GB erwartet."
v_hostname "$CT_HOSTNAME" || die "Ungueltiger Hostname: $CT_HOSTNAME"
[ -n "$FORCE_ID" ] && { v_id "$FORCE_ID" || die "Ungueltige --id: $FORCE_ID (100-999999999)"; }
v_nameserver "$NAMESERVER" || die "Ungueltige --nameserver '$NAMESERVER' (Form: 1.1.1.1[,8.8.8.8])."
NAMESERVER="$(printf '%s' "$NAMESERVER" | tr ' ' ',' | sed 's/,\+/,/g; s/^,//; s/,$//')"
if [ "$NET_MODE" = static ]; then
  v_cidr "$STATIC_IP" || die "Ungueltige --static-ip '$STATIC_IP' (Form: 192.168.1.50/24)."
  if ! v_ip "$GATEWAY"; then interactive || die "Fuer statische IP ist --gateway <IP> erforderlich (oder interaktiv angeben)."; fi
  [ "${STATIC_IP%%/*}" != "$GATEWAY" ] || die "Gateway darf nicht gleich der CT-IP sein."
fi

# ------------------------------------------------------------------- Helfer
need_cmd(){ command -v "$1" >/dev/null 2>&1 || die "Befehl fehlt auf dem Host: $1"; }

find_free_id(){
  local id
  for id in $(seq 100 9999); do
    pct status "$id" >/dev/null 2>&1 && continue
    qm status "$id" >/dev/null 2>&1 && continue
    echo "$id"; return 0
  done
  return 1
}
id_used(){ pct status "$1" >/dev/null 2>&1 || qm status "$1" >/dev/null 2>&1; }

host_arch(){
  case "$(dpkg --print-architecture 2>/dev/null || true)" in
    amd64|arm64) dpkg --print-architecture ;;
    *) case "$(uname -m)" in x86_64) echo amd64 ;; aarch64|arm64) echo arm64 ;; *) echo amd64 ;; esac ;;
  esac
}

# Aktuellen Stand vom offiziellen Upstream: Release-Tag falls vorhanden,
# sonst gepinnter main-HEAD-SHA (Repo hat aktuell keine Releases/Tags).
resolve_app_ref(){
  local tag sha
  tag="$(curl -fsSL --max-time 20 "$REPO_API/releases/latest" 2>/dev/null \
        | grep -o '"tag_name": *"[^"]*"' | head -n1 | cut -d'"' -f4 || true)"
  if [ -n "$tag" ]; then echo "$tag"; return 0; fi
  sha="$(curl -fsSL --max-time 20 "$REPO_API/commits/main" 2>/dev/null \
        | grep -o '"sha": *"[0-9a-f]\{40\}"' | head -n1 | grep -oE '[0-9a-f]{40}' || true)"
  [ -n "$sha" ] && { echo "$sha"; return 0; }
  # Bewusst KEIN unpinned "main"-Fallback: ein bewegliches Ziel als root
  # auszufuehren widerspricht dem Pinning (Fix #4). Lieber laut abbrechen.
  die "Konnte die Upstream-Version nicht aufloesen (GitHub-API nicht erreichbar oder Rate-Limit). Bitte erneut versuchen."
}

find_existing_ct(){
  local id name
  if [ -n "$FORCE_ID" ] && pct status "$FORCE_ID" >/dev/null 2>&1; then echo "$FORCE_ID"; return 0; fi
  for id in $(pct list 2>/dev/null | awk 'NR>1{print $1}'); do
    name="$(pct config "$id" 2>/dev/null | awk -F':[[:space:]]' '/^hostname:/{print $2; exit}')"
    if [ "$name" = "$CT_HOSTNAME" ] || [ "$name" = "$APP_ID" ]; then echo "$id"; return 0; fi
  done
  return 1
}

ensure_running(){
  local id="$1" st
  st="$(pct status "$id" 2>/dev/null | awk '{print $2}')"
  [ "$st" = "running" ] && return 0
  info "Container $id ist '$st' – starte ..."
  pct start "$id" >/dev/null 2>&1 || true
  for _try in $(seq 1 60); do
    sleep 1
    [ "$(pct status "$id" 2>/dev/null | awk '{print $2}')" = "running" ] && { ok "Container $id laeuft."; return 0; }
  done
  die "Container $id startet nicht (Timeout 60s)."
}
ct_ip(){
  pct exec "$1" -- hostname -I 2>/dev/null | tr ' ' '\n' | grep -v '^$' | grep -v '^127\.' | head -n1 || true
}

verify_ct(){
  local id="$1" ip="$2" rc=0 code
  if pct exec "$id" -- systemctl is-active --quiet haushaltsbuch; then ok "haushaltsbuch.service aktiv"; else err "haushaltsbuch.service NICHT aktiv"; rc=1; fi
  if pct exec "$id" -- systemctl is-active --quiet nginx; then ok "nginx aktiv"; else err "nginx NICHT aktiv"; rc=1; fi
  code="$(pct exec "$id" -- curl -sL -o /dev/null -w '%{http_code}' "http://127.0.0.1:$WEB_PORT/" 2>/dev/null || true)"
  if [ "$code" = "200" ]; then ok "Web-UI HTTP 200"; else err "Web-UI antwortet '$code' (erwartet 200)"; rc=1; fi
  code="$(pct exec "$id" -- curl -sL -o /dev/null -w '%{http_code}' "http://127.0.0.1:$WEB_PORT/api/health" 2>/dev/null || true)"
  if [ "$code" = "200" ]; then ok "API /api/health HTTP 200"; else err "API antwortet '$code'"; rc=1; fi
  return "$rc"
}

# ================================================================ INNER-SKRIPT
# Wird in den CT gepusht und dort als root ausgefuehrt. Idempotent:
# Installation UND Update nutzen dieselbe Datei (Daten/DB bleiben erhalten,
# vor jedem Lauf wird ein SQLite-Backup nach data/backups/ geschrieben).
write_inner_script(){
  cat > "$1" <<'INNER_EOF'
#!/bin/bash
set -Eeuo pipefail
PORT="${PORT:-8098}"
APP_DIR="${APP_DIR:-/opt/haushaltsbuch}"
APP_PORT="${APP_PORT:-8099}"
REPO_URL="${REPO_URL:-https://github.com/HatchetMan111/HausHaltsBuchServer}"
BRANCH="${BRANCH:-main}"
APP_REF="${APP_REF:-}"
APP_USER="haushaltsbuch"
LOG=/var/log/haushaltsbuch.log
info(){ printf '\033[1;34m[i]\033[0m %s\n' "$*"; }
ok(){ printf '\033[1;32m[OK]\033[0m %s\n' "$*"; }
warn(){ printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
err(){ printf '\033[1;31m[X]\033[0m %s\n' "$*" >&2; }
on_error(){ local c=$? l=$1; err "Inner-Setup abgebrochen (Exit $c, Zeile $l).";
  journalctl -u haushaltsbuch -n 40 --no-pager >&2 2>/dev/null || true; exit "$c"; }
trap 'on_error $? $LINENO' ERR

export DEBIAN_FRONTEND=noninteractive
info "Basis-Pakete (python3, venv, nginx, sqlite3, ...) ..."
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  curl ca-certificates gnupg python3 python3-venv python3-pip \
  nginx sqlite3 logrotate tzdata >/dev/null
ok "Basis-Pakete installiert."

# System-User (kein root-Dienst noetig; laeuft im unprivilegierten CT)
id -u "$APP_USER" >/dev/null 2>&1 || \
  useradd --system --home-dir "$APP_DIR" --shell /usr/sbin/nologin "$APP_USER"
mkdir -p "$APP_DIR/data/uploads" "$APP_DIR/data/backups"
touch "$LOG"
chown "$APP_USER:$APP_USER" "$LOG" 2>/dev/null || true
chmod 0640 "$LOG" 2>/dev/null || true

# Version: Release-Tag falls vorhanden, sonst main-HEAD-SHA (gepinnt)
if [ -z "$APP_REF" ]; then
  APP_REF="$(curl -fsSL --max-time 20 https://api.github.com/repos/HatchetMan111/HausHaltsBuchServer/releases/latest 2>/dev/null \
    | grep -o '"tag_name": *"[^"]*"' | head -n1 | cut -d'"' -f4 || true)"
  [ -n "$APP_REF" ] || APP_REF="$(curl -fsSL --max-time 20 https://api.github.com/repos/HatchetMan111/HausHaltsBuchServer/commits/main 2>/dev/null \
    | grep -o '"sha": *"[0-9a-f]\{40\}"' | head -n1 | grep -oE '[0-9a-f]{40}' || true)"
  [ -n "$APP_REF" ] || { err "Konnte Upstream-Ref nicht aufloesen (GitHub-API). Kein unpinned '$BRANCH'-Fallback – Abbruch."; exit 1; }
fi
info "Installiere/updatete auf Ref: $APP_REF (Quelle: $REPO_URL)"

# Node >= 20 (Build der React-App), via NodeSource-Repo
if ! command -v node >/dev/null 2>&1 || [ "$(node -v 2>/dev/null | cut -c2- | cut -d. -f1)" -lt 20 ]; then
  info "Installiere Node.js 22 via NodeSource ..."
  install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
    | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg \
    || { err "NodeSource-GPG-Key-Download fehlgeschlagen – Abbruch."; exit 1; }
  [ -s /etc/apt/keyrings/nodesource.gpg ] || { err "NodeSource-Keyring leer – Abbruch."; exit 1; }
  actual_fpr="$(gpg --show-keys --with-colons /etc/apt/keyrings/nodesource.gpg 2>/dev/null | awk -F: '$1=="fpr"{print $10; exit}')"
  [ "$actual_fpr" = "6F71F525282841EEDAF851B42F59B5F99B1BE0B4" ] \
    || { err "Unerwarteter NodeSource-Key-Fingerprint: ${actual_fpr:-<keiner>} (erwartet 6F71F525282841EEDAF851B42F59B5F99B1BE0B4) – Abbruch."; exit 1; }
  ok "NodeSource-Key per Fingerprint verifiziert."
  echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main" \
    > /etc/apt/sources.list.d/nodesource.list
  apt-get update -qq
  apt-get install -y nodejs
  ok "Node.js $(node -v)"
else
  ok "Node.js $(node -v) vorhanden."
fi

# DB-Backup VOR dem Update (SQLite-konsistent, nicht nur cp der .db)
DB="$APP_DIR/data/haushaltsbuch.db"
if [ -f "$DB" ]; then
  bk="$APP_DIR/data/backups/haushaltsbuch-$(date +%Y%m%d-%H%M%S).db"
  sqlite3 "$DB" ".backup $bk" || { err "DB-Backup nach $bk fehlgeschlagen – Abbruch vor dem Codewechsel."; exit 1; }
  ok "DB-Backup: $bk"
fi

# App-Code (Tarball zum gepinnten Ref), alter Code als app.old behalten
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
curl -fsSL --retry 3 "${REPO_URL%.git}/archive/$APP_REF.tar.gz" -o "$TMP/app.tar.gz"
info "Tarball SHA256 (Ref $APP_REF): $(sha256sum "$TMP/app.tar.gz" | awk '{print $1}')"
tar -xzf "$TMP/app.tar.gz" -C "$TMP"
SRC="$(find "$TMP" -mindepth 1 -maxdepth 1 -type d | head -n1)"
[ -n "$SRC" ] || { err "Tarball-Layout unerwartet."; exit 1; }
if [ -d "$APP_DIR/backend" ] || [ -d "$APP_DIR/frontend" ]; then
  rm -rf "$APP_DIR/app.old"; mkdir -p "$APP_DIR/app.old"
  for d in backend frontend deploy; do [ -e "$APP_DIR/$d" ] && mv "$APP_DIR/$d" "$APP_DIR/app.old/" || true; done
fi
cp -a "$SRC/backend" "$APP_DIR/backend"
cp -a "$SRC/frontend" "$APP_DIR/frontend"
cp -a "$SRC/deploy" "$APP_DIR/deploy" 2>/dev/null || true

info "Python-venv + Abhaengigkeiten ..."
[ -d "$APP_DIR/venv" ] || python3 -m venv "$APP_DIR/venv"
"$APP_DIR/venv/bin/pip" install --upgrade pip
"$APP_DIR/venv/bin/pip" install -r "$APP_DIR/backend/requirements.txt"

info "React-Frontend bauen (vite) ..."
cd "$APP_DIR/frontend"
if [ -f package-lock.json ]; then npm ci --no-audit --no-fund --loglevel=error
else npm install --no-audit --no-fund --loglevel=error; fi
npm run build
rm -rf "$APP_DIR/static"; mkdir -p "$APP_DIR/static"
cp -a "$APP_DIR/frontend/dist/." "$APP_DIR/static/"
ok "Frontend gebaut -> $APP_DIR/static"

info "nginx (Port $PORT -> 127.0.0.1:$APP_PORT) ..."
cat > /etc/nginx/sites-available/haushaltsbuch <<NGEOF
server {
    listen ${PORT} default_server;
    listen [::]:${PORT} default_server;
    server_name _;
    client_max_body_size 25m;
    access_log /var/log/nginx/haushaltsbuch_access.log;
    error_log  /var/log/nginx/haushaltsbuch_error.log;
    location /api/ {
        proxy_pass http://127.0.0.1:${APP_PORT};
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
NGEOF
ln -sf /etc/nginx/sites-available/haushaltsbuch /etc/nginx/sites-enabled/haushaltsbuch
rm -f /etc/nginx/sites-enabled/default
chown -R "$APP_USER:$APP_USER" "$APP_DIR/backend" "$APP_DIR/venv" "$APP_DIR/static" "$APP_DIR/data"
chmod 0755 "$APP_DIR" "$APP_DIR/static"
nginx -t
systemctl enable nginx >/dev/null 2>&1 || true
systemctl restart nginx

info "systemd-Unit haushaltsbuch (User=$APP_USER, Autostart) ..."
cat > /etc/systemd/system/haushaltsbuch.service <<UNITEOF
[Unit]
Description=Haushaltsbuch (FastAPI + React, lokal)
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=$APP_USER
WorkingDirectory=$APP_DIR/backend
Environment=HAUSHALTSBUCH_APP_DIR=$APP_DIR
Environment=HAUSHALTSBUCH_DATA_DIR=$APP_DIR/data
Environment=HAUSHALTSBUCH_DB=$APP_DIR/data/haushaltsbuch.db
Environment=HAUSHALTSBUCH_PORT=$APP_PORT
ExecStart=$APP_DIR/venv/bin/python -m uvicorn app.main:app --host 127.0.0.1 --port $APP_PORT
Restart=always
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
StandardOutput=append:$LOG
StandardError=append:$LOG
[Install]
WantedBy=multi-user.target
UNITEOF
systemctl daemon-reload
systemctl enable haushaltsbuch >/dev/null 2>&1 || true
systemctl restart haushaltsbuch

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

# Diese Datei als Update-Befehl im CT ablegen (self-contained)
if [ -f "${0:-}" ]; then install -m 0755 "$0" /usr/local/bin/haushaltsbuch-update 2>/dev/null || true; fi
printf '%s\n' "$APP_REF" > "$APP_DIR/.installed-ref"

info "Warte auf API (127.0.0.1:$APP_PORT/api/health) ..."
okflag=0
for _try in $(seq 1 90); do
  if curl -fsS "http://127.0.0.1:$APP_PORT/api/health" >/dev/null 2>&1; then ok "API antwortet."; okflag=1; break; fi
  sleep 1
done
[ "$okflag" = 1 ] || { err "API antwortet nach 90s nicht."; journalctl -u haushaltsbuch -n 40 --no-pager >&2 || true; exit 1; }
ok "Inner-Setup abgeschlossen (Ref $APP_REF)."
INNER_EOF
}

# ============================================================== STATUS/UPDATE
run_status(){
  local found ip
  found="$(find_existing_ct)" || die "Kein Haushaltsbuch-Container gefunden (Host: $CT_HOSTNAME / --id setzen)."
  ensure_running "$found"
  ip="$(ct_ip "$found")"
  header "$APP_NAME – Status"
  ok "Container: $found ($CT_HOSTNAME)"
  ok "IP:        ${ip:-unbekannt}"
  ok "Web-UI:    http://${ip:-<IP>}:$WEB_PORT"
  pct exec "$found" -- bash -c 'printf "Installierte Version: "; cat /opt/haushaltsbuch/.installed-ref 2>/dev/null || echo unbekannt; systemctl is-active haushaltsbuch nginx' || true
}

run_uninstall(){
  local found ans=""
  found="$(find_existing_ct)" || die "Kein Haushaltsbuch-Container gefunden."
  warn "Loesche Container $found ($CT_HOSTNAME) inkl. aller Daten (SQLite-DB)!"
  if interactive; then
    printf 'Zum Bestaetigen CT-ID eingeben: ' > /dev/tty
    IFS= read -r ans < /dev/tty || ans=""
    [ "$ans" = "$found" ] || die "Bestaetigung falsch – Abbruch, nichts geloescht."
  fi
  pct stop "$found" >/dev/null 2>&1 || true
  pct destroy "$found" --purge >/dev/null 2>&1 || pct destroy "$found" || die "Container $found konnte nicht geloescht werden."
  ok "Container $found geloescht."
}

run_update(){
  local found ip newref oldref inner
  header "$APP_NAME – Update"
  found="$(find_existing_ct)" || die "Kein Haushaltsbuch-Container gefunden – zuerst installieren oder --id setzen."
  ensure_running "$found"
  oldref="$(pct exec "$found" -- cat /opt/haushaltsbuch/.installed-ref 2>/dev/null || echo unbekannt)"
  newref="$(resolve_app_ref)"
  info "Version im CT: $oldref  ->  Upstream aktuell: $newref"
  if ! pct exec "$found" -- getent hosts raw.githubusercontent.com >/dev/null 2>&1; then
    warn "DNS im CT defekt – Fallback-Nameserver schreiben ..."
    pct set "$found" --nameserver 1.1.1.1,8.8.8.8 || warn "pct set --nameserver fehlgeschlagen - DNS im CT manuell pruefen." 
  fi
  inner="$(mktemp)"; chmod +x "$inner"; INNER_TMP="$inner"
  write_inner_script "$inner"
  pct push "$found" "$inner" /root/haushaltsbuch-inner.sh
  pct exec "$found" -- env PORT="$WEB_PORT" APP_PORT="$APP_PORT" APP_DIR="$APP_DIR" \
    REPO_URL="$REPO_URL" APP_REF="$newref" \
    bash /root/haushaltsbuch-inner.sh
  rm -f "$inner"
  ip="$(ct_ip "$found")"
  header "Update abgeschlossen ($oldref -> $newref)"
  verify_ct "$found" "$ip" || die "Verifikation nach Update fehlgeschlagen – Logs: pct exec $found -- journalctl -u haushaltsbuch -n 100 --no-pager"
  ok "Web-UI: http://${ip:-<IP>}:$WEB_PORT  (DB-Backup im CT unter $APP_DIR/data/backups/)"
}

# ================================================================== INSTALL
run_install(){
  local arch tstorage template="" avail ip ref inner
  [ "$(id -u)" -eq 0 ] || die "Bitte als root auf dem Proxmox-Host ausfuehren."
  for c in pct pveam pvesm wget curl awk; do need_cmd "$c"; done
  header "$APP_NAME – Installation (LXC, unprivileged bevorzugt)"
  warn "Vor dem Fortfahren: Host-Backup/Snapshot pruefen (z. B. vzdump bzw. Datacenter-Backup). Die App hat KEINE Auth – nur LAN/VLAN, nicht ins Internet."

  # ---- Interaktive Abfragen (Defaults = empfohlene Werte) ----
  local def_id; def_id="$(find_free_id || echo 110)"
  if [ -z "$FORCE_ID" ]; then ask FORCE_ID "Container-ID" "$def_id" v_id; fi
  id_used "$FORCE_ID" && die "Container/VM-ID $FORCE_ID ist bereits belegt. Bitte andere ID waehlen."
  ask CT_HOSTNAME "Container-Hostname" "$CT_HOSTNAME" v_hostname
  ask CORES "CPU-Kerne (vCPU)" "$CORES" v_cores
  ask MEMORY "RAM in MB" "$MEMORY" v_memory
  ask DISK "Disk-Groesse in GB" "$DISK" v_disk

  # Storage-Liste anbieten (pvesm status: Name Type Status Total Used Available)
  if [ -z "$STORAGE" ]; then
    info "Aktive Storages:"; pvesm status 2>/dev/null | awk 'NR>1{printf "  - %s (%s, frei %s MiB)\n", $1, $2, $6/1024}' || true
    local def_storage="local-lvm"; v_storage_exists "$def_storage" || def_storage="$(pvesm status 2>/dev/null | awk 'NR>1 && $3=="active"{print $1; exit}')"
    ask STORAGE "Storage fuer Root-Disk" "${def_storage:-local-lvm}" v_storage_exists
  fi
  v_storage_exists "$STORAGE" || die "Storage '$STORAGE' nicht aktiv gefunden (pvesm status pruefen)."

  # Ressourcen-Plausibilitaet (nur Warnungen)
  local hn; hn="$(nproc 2>/dev/null || echo 2)"
  [ "$CORES" -gt "$hn" ] && warn "vCPU ($CORES) > Host-Kerne ($hn) – Overcommit, ok aber langsam."
  local hmem; hmem=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo 2>/dev/null || echo 2097152) / 1024 ))
  [ "$MEMORY" -gt "$hmem" ] && warn "RAM ($MEMORY MB) > Host-RAM ($hmem MB)."
  local sfree; sfree="$(pvesm status 2>/dev/null | awk -v s="$STORAGE" '$1==s{print $6/1024/1024; exit}')"
  if [ -z "$sfree" ]; then
    warn "Freien Storage-Platz fuer $STORAGE nicht ermittelt - bitte pruefen, ob ${DISK} GB passen."
  elif ! awk -v d="$DISK" -v f="$sfree" 'BEGIN{exit !(d<f)}'; then
    warn "Disk ($DISK GB) evtl. groesser als freier Storage-Platz (${sfree} GB) – bitte pruefen."
  fi

  local def_priv="j"; [ "$UNPRIVILEGED" != "1" ] && def_priv="n"
  ask_yesno UNPRIVILEGED "Unprivilegierter Container? (empfohlen)" "$def_priv"
  if [ "$UNPRIVILEGED" -eq 0 ]; then
    warn "PRIVILEGED gewaehlt: CT-root = Host-root (UID 0). Haushaltsbuch braucht KEINE Privilegien (kein FUSE/TUN/Kernel-Modul). Nur fortfahren, wenn du einen konkreten Grund hast."
    if interactive; then
      local confirm=""; printf 'Zum Bestaetigen PRIVILEGED eingeben: ' > /dev/tty
      IFS= read -r confirm < /dev/tty || confirm=""
      [ "$confirm" = "PRIVILEGED" ] || die "Abbruch – Container bleibt unprivileged (Standard)."
    fi
  fi

  ask BRIDGE "Bridge" "$BRIDGE" v_bridge
  local use_static=0
  ask_yesno use_static "Statische IP statt DHCP?" "n"
  if [ "$use_static" -eq 1 ]; then
    NET_MODE="static"
    local def_gw def_ip binfo
    def_gw="${GATEWAY:-$(ip route 2>/dev/null | awk '/^default/{print $3; exit}')}"
    binfo="$(ip -4 -o addr show dev "$BRIDGE" 2>/dev/null | awk '{split($4,a,"/"); print a[1]"/"a[2]; exit}')"
    def_ip=""
    [ -n "$binfo" ] && def_ip="$(printf '%s' "$binfo" | awk -F'[/.]' '{print $1"."$2"."$3".50/"$5}')"
    ask STATIC_IP "Statische IP mit Prefix (CIDR)" "${STATIC_IP:-$def_ip}" v_cidr
    ask GATEWAY "Gateway (IP)" "$def_gw" v_ip
    [ "${STATIC_IP%%/*}" != "$GATEWAY" ] || die "Gateway == CT-IP – bitte korrigieren."
    ask NAMESERVER "DNS-Nameserver (leer = Gateway/DHCP)" "$GATEWAY" v_nameserver
  else
    NET_MODE="dhcp"; STATIC_IP=""; GATEWAY=""
    ask NAMESERVER "DNS-Nameserver fuer den CT (leer = DHCP-Standard)" "" v_nameserver
  fi

  if [ -z "$CT_PASSWORD" ] && interactive; then
    printf 'CT-root-Passwort (optional, leer = kein Passwort-Login; Anzeige aus): ' > /dev/tty
    local pw1="" pw2=""
    IFS= read -r -s pw1 < /dev/tty || pw1=""
    printf '\n' > /dev/tty
    if [ -n "$pw1" ]; then
      [ "${#pw1}" -ge 8 ] || die "Passwort zu kurz (mind. 8 Zeichen) – oder leer lassen."
      printf 'Passwort wiederholen: ' > /dev/tty
      IFS= read -r -s pw2 < /dev/tty || pw2=""; printf '\n' > /dev/tty
      [ "$pw1" = "$pw2" ] || die "Passwoerter stimmen nicht ueberein."
      CT_PASSWORD="$pw1"
    fi
  fi

  header "Zusammenfassung vor dem Start"
  cat <<EOF
  Container-ID   : $FORCE_ID  ($CT_HOSTNAME)
  Ressourcen     : $CORES vCPU, ${MEMORY} MB RAM, ${DISK} GB Disk auf $STORAGE
  Modus          : $([ "$UNPRIVILEGED" = 1 ] && echo unprivileged || echo PRIVILEGED)
  Netzwerk       : Bridge $BRIDGE, $([ "$NET_MODE" = static ] && echo "static $STATIC_IP (GW $GATEWAY)" || echo "DHCP")${NAMESERVER:+, DNS $NAMESERVER}
  Root-Passwort  : $([ -n "$CT_PASSWORD" ] && echo gesetzt || echo nicht gesetzt)
EOF
  local go=0
  ask_yesno go "Jetzt installieren?" "j"
  [ "$go" = 1 ] || die "Abbruch durch Anwender – nichts wurde erstellt."

  # ---- Template (arch-passend, neueste Debian-13/12-standard) ----
  arch="$(host_arch)"
  tstorage="$(pvesm status --content vztmpl 2>/dev/null | awk 'NR>1 && $3=="active"{print $1; exit}')"
  [ -n "$tstorage" ] || die "Kein aktiver Storage mit Inhalt 'vztmpl' gefunden (pvesm status --content vztmpl pruefen)."
  info "Aktualisiere Template-Index (pveam update) ..."
  pveam update >/dev/null 2>&1 || warn "pveam update fehlgeschlagen – verwende vorhandene Liste."
  avail="$(pveam available 2>/dev/null | grep -oE "debian-[0-9]+-standard_[^_[:space:]]+_${arch}\\.tar\\.zst" | sort -rV | head -n1 || true)"
  [ -n "$avail" ] || avail="$(pveam list "$tstorage" 2>/dev/null | grep -oE "debian-[0-9]+-standard_[^_[:space:]]+_${arch}\\.tar\\.zst" | sort -rV | head -n1 || true)"
  [ -n "$avail" ] || die "Kein Debian-Standard-Template fuer Architektur $arch gefunden. Bitte 'pveam update' pruefen und Template manuell laden: pveam download $tstorage $avail"
  if pveam list "$tstorage" 2>/dev/null | grep -qF "$avail"; then
    ok "Template vorhanden: $avail"
  else
    info "Lade Template $avail ..."
    if pveam download "$tstorage" "$avail" >/dev/null 2>&1; then
      ok "Template geladen."
    else
      die "pveam download fehlgeschlagen. Template manuell laden: pveam download $tstorage $avail (Storage-Pfad/Platz pruefen) - kein unverifizierter Direkt-Download per curl."
    fi
  fi
  template="${tstorage}:vztmpl/${avail}"

  ref="$(resolve_app_ref)"
  info "App-Version/Ref vom Upstream: $ref"

  # ---- pct create ----
  local net0="name=eth0,bridge=${BRIDGE},ip=dhcp"
  [ "$NET_MODE" = static ] && net0="name=eth0,bridge=${BRIDGE},ip=${STATIC_IP},gw=${GATEWAY}"
  local -a create_opts=(
    --hostname "$CT_HOSTNAME" --cores "$CORES" --memory "$MEMORY" --swap 512
    --rootfs "${STORAGE}:${DISK}" --net0 "$net0"
    --onboot 1 --features nesting=1 --unprivileged "$UNPRIVILEGED"
    --description "$APP_NAME (lokal, React+FastAPI) – Port $WEB_PORT, Ref $ref"
    --start 1
  )
  [ -n "$NAMESERVER" ] && create_opts+=(--nameserver "$NAMESERVER")
  # Root-Passwort wird bewusst NICHT als --password an pct create gegeben
  # (waere kurz in /proc/<pid>/cmdline sichtbar), sondern unten per chpasswd.
  info "Erstelle Container $FORCE_ID ..."
  pct create "$FORCE_ID" "$template" "${create_opts[@]}"
  CREATED_CT_ID="$FORCE_ID"

  # pct create --start meldet Erfolg auch bei Spawn-Fehler -> aktiv verifizieren
  local st=""
  for _try in $(seq 1 30); do
    sleep 1
    st="$(pct status "$FORCE_ID" 2>/dev/null | awk '{print $2}')"
    [ "$st" = "running" ] && break
  done
  [ "$st" = "running" ] || die "Container $FORCE_ID laeuft nicht (Status: ${st:-unbekannt}). Diagnose: pct start $FORCE_ID; journalctl -u pve-container@$FORCE_ID. Loeschen: dieses Skript mit --uninstall --id $FORCE_ID"
  ok "Container $FORCE_ID laeuft."

  if [ -n "$CT_PASSWORD" ]; then
    printf 'root:%s\n' "$CT_PASSWORD" | pct exec "$FORCE_ID" -- chpasswd \
      || die "CT-root-Passwort konnte nicht gesetzt werden (pct exec/chpasswd). Manuell nachholen: pct enter $FORCE_ID && passwd"
    CT_PASSWORD=""; ROOT_PW_SET=1
    ok "CT-root-Passwort gesetzt (per chpasswd, kein CLI-Argument)."
  fi

  for _try in $(seq 1 90); do
    ip="$(ct_ip "$FORCE_ID")"
    [ -n "$ip" ] && break
    sleep 1
  done
  [ -n "${ip:-}" ] || die "Container bekommt keine IP (DHCP-Timeout). Bridge $BRIDGE / DHCP / statische-IP-Konfiguration pruefen."
  ok "Container-IP: $ip"

  if ! pct exec "$FORCE_ID" -- getent hosts raw.githubusercontent.com >/dev/null 2>&1; then
    warn "DNS im CT defekt – setze Fallback-Nameserver (1.1.1.1/8.8.8.8) ..."
    pct set "$FORCE_ID" --nameserver 1.1.1.1,8.8.8.8 || warn "pct set --nameserver fehlgeschlagen - DNS im CT manuell pruefen." 
  fi

  inner="$(mktemp)"; chmod +x "$inner"; INNER_TMP="$inner"
  write_inner_script "$inner"
  pct push "$FORCE_ID" "$inner" /root/haushaltsbuch-inner.sh
  pct exec "$FORCE_ID" -- env PORT="$WEB_PORT" APP_PORT="$APP_PORT" APP_DIR="$APP_DIR" \
    REPO_URL="$REPO_URL" APP_REF="$ref" bash /root/haushaltsbuch-inner.sh
  rm -f "$inner"

  header "Verifikation"
  # Ergebnis einsammeln statt unter set -e abzubrechen: Die Zusammenfassung
  # (URL/IP) braucht der Nutzer gerade dann, wenn die Verifikation fehlschlaegt.
  local verify_rc=0
  verify_ct "$FORCE_ID" "$ip" || verify_rc=$?

  header "Fertig – $APP_NAME"
  cat <<EOF
  ${C_BOLD}Web-UI${C_RESET}        http://$ip:$WEB_PORT
  ${C_BOLD}API-Doku (FastAPI)${C_RESET} http://$ip:$WEB_PORT/docs
  ${C_BOLD}Container${C_RESET}     $FORCE_ID ($CT_HOSTNAME), $([ "$UNPRIVILEGED" = 1 ] && echo unprivileged || echo PRIVILEGED), Ref $ref
  ${C_BOLD}Root-Passwort${C_RESET} $([ "$ROOT_PW_SET" = 1 ] && echo "gesetzt (Wert wird nicht angezeigt)" || echo "keines gesetzt – Zugriff via 'pct enter $FORCE_ID' / Proxmox-Konsole")
  ${C_BOLD}App-Passwort${C_RESET}  KEINES – die App hat keine Authentifizierung. Nur im LAN/VLAN nutzen!
  ${C_BOLD}Ports${C_RESET}         $WEB_PORT (nginx, oeffentlich im LAN) -> $APP_PORT nur 127.0.0.1 im CT
  ${C_BOLD}Daten${C_RESET}         $APP_DIR/data/haushaltsbuch.db (SQLite, WAL) – Backups: $APP_DIR/data/backups/
  ${C_BOLD}Logs${C_RESET}          pct exec $FORCE_ID -- journalctl -u haushaltsbuch -f

  ${C_BOLD}Update${C_RESET}        bash haushaltsbuch-lxc-installer.sh --update   (DB bleibt, Backup wird geschrieben)
                          oder im CT: haushaltsbuch-update
  ${C_BOLD}Status${C_RESET}        bash haushaltsbuch-lxc-installer.sh --status
  ${C_BOLD}Deinstallieren${C_RESET} bash haushaltsbuch-lxc-installer.sh --uninstall
EOF
  if [ "$verify_rc" -ne 0 ]; then
    warn "Mindestens eine Verifikation ist fehlgeschlagen (s. o.) – der CT laeuft, das Setup ist aber nicht verifiziert. Resume: bash $0 --update --id $FORCE_ID"
    exit "$verify_rc"
  fi
  warn "Erster Start: Verwaltung -> System -> Demo-Daten laden, oder Bank-CSV unter Import & Export hochladen."
}

# ==================================================================== MENUE
main(){
  # Root nur fuer pct-Aktionen noetig; --help laeuft schon oben durch.
  if [ -z "$MODE" ] && [ "$FLAGS_GIVEN" -eq 0 ] && interactive; then
    header "$APP_NAME – Proxmox-LXC"
    printf '1) Installieren\n2) Update\n3) Status\n4) Deinstallieren\n0) Abbruch\n' > /dev/tty
    local choice=""
    printf 'Auswahl: ' > /dev/tty
    IFS= read -r choice < /dev/tty || choice=""
    case "$choice" in
      1) MODE="install" ;;
      2) MODE="update" ;;
      3) MODE="status" ;;
      4) MODE="uninstall" ;;
      0|"") die "Abbruch – nichts passiert." ;;
      *) die "Ungueltige Auswahl: $choice" ;;
    esac
  fi
  [ -z "$MODE" ] && MODE="install"
  case "$MODE" in
    install)   run_install ;;
    update)    [ "$(id -u)" -eq 0 ] || die "Bitte als root ausfuehren."; run_update ;;
    status)    [ "$(id -u)" -eq 0 ] || die "Bitte als root ausfuehren."; run_status ;;
    uninstall) [ "$(id -u)" -eq 0 ] || die "Bitte als root ausfuehren."; run_uninstall ;;
    *) die "Unbekannter Modus: $MODE" ;;
  esac
}
main "$@"
