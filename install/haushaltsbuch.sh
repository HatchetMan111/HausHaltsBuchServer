#!/bin/bash
# =============================================================================
#  DEPRECATED – dieser Installer ist nur noch ein Wrapper.
#
#  Der kanonische, interaktive Installer ist jetzt:
#    install/haushaltsbuch-lxc-installer.sh
#  (Menus, Validierung, Trap/Cleanup + Resume-Hinweis, gepinnter Upstream-SHA,
#   DB-Backup vor Updates, System-User statt root-Dienst.)
#
#  Warum Wrapper statt zwei Installer? Die beiden Host-Scripts (mit je eigenem
#  Inner-Skript) liefen auseinander und konnten sich gegenseitig die
#  systemd-Unit ueberschreiben (User=root vs. System-User). Es gibt jetzt
#  genau EINE Wahrheit: haushaltsbuch-lxc-installer.sh inkl. eingebettetem
#  Inner-Setup. Die alte Einzeiler-URL bleibt funktionsfaehig und delegiert.
#
#  Alle bisherigen Optionen werden unveraendert durchgereicht:
#    --id --hostname --cores --memory --disk --update --status --uninstall --help
#  (zusaetzlich kennt der kanonische Installer u. a. --storage, --bridge,
#   --static-ip/--gateway, --password, --yes.)
#
#  Einzeiler (unveraendert):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/HausHaltsBuchServer/main/install/haushaltsbuch.sh)"
# =============================================================================

set -Eeuo pipefail

CANONICAL_URL="${HAUSHALTSBUCH_INSTALLER_URL:-https://raw.githubusercontent.com/HatchetMan111/HausHaltsBuchServer/main/install/haushaltsbuch-lxc-installer.sh}"

printf '[!] Deprecated-Wrapper: delegiere an den kanonischen Installer\n    %s\n' "$CANONICAL_URL" >&2

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

if command -v curl >/dev/null 2>&1; then
  curl -fsSL --retry 3 "$CANONICAL_URL" -o "$tmp" \
    || { printf '[X] Konnte den kanonischen Installer nicht laden: %s\n' "$CANONICAL_URL" >&2; exit 1; }
elif command -v wget >/dev/null 2>&1; then
  wget -qO "$tmp" "$CANONICAL_URL" \
    || { printf '[X] Konnte den kanonischen Installer nicht laden: %s\n' "$CANONICAL_URL" >&2; exit 1; }
else
  printf '[X] Weder curl noch wget vorhanden. Bitte den kanonischen Installer manuell holen:\n    %s\n' "$CANONICAL_URL" >&2
  exit 1
fi

[ -s "$tmp" ] || { printf '[X] Download leer (%s) – Abbruch, nichts ausgefuehrt.\n' "$CANONICAL_URL" >&2; exit 1; }

# Bewusst kein `exec`: Trap raeumt die Temp-Datei auf, Exit-Code wird 1:1
# durchgereicht, stdin bleibt fuer die interaktiven Prompts des Kanonischen erhalten.
bash "$tmp" "$@"
