#!/usr/bin/env bash
# SSH-Notify — installateur / désinstalleur
set -Eeuo pipefail
trap 'echo "❌ Erreur à la ligne $LINENO" >&2; exit 1' ERR
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
umask 022

die(){ echo "❌ $*" >&2; exit 1; }
usage(){ cat <<'USAGE'
Usage:
  sudo bash ssh-notify-install.sh [-y] [--webhook-file FICHIER | --webhook URL] [--with-mail]
  sudo bash ssh-notify-install.sh --remove [--keep-log] [--purge-packages]

Options:
  -y                   Pas de questions (non-interactif)
  --webhook-file FILE  Lit l'URL du webhook dans FILE (/dev/stdin accepté) — recommandé
  --webhook URL        Idem en argument : visible dans `ps` et l'historique du shell
  --with-mail          Installe aussi un client mail (rapport hebdomadaire par e-mail)
  --remove             Désinstalle tout (scripts, .env, PAM, systemd, logrotate)
  --keep-log           Conserve les journaux à la désinstallation
  --purge-packages     Supprime les paquets que CET installateur a ajoutés
USAGE
}

ASSUME_Y=false; REMOVE=false; KEEP_LOG=false; PURGE_PKGS=false; WITH_MAIL=false; WEBHOOK_NEW=""
while (( $# )); do
  case "$1" in
    -y) ASSUME_Y=true;;
    --webhook) [[ -n "${2:-}" ]] || die "--webhook nécessite une valeur"; WEBHOOK_NEW="$2"; shift;;
    --webhook-file) [[ -r "${2:-}" ]] || die "--webhook-file : fichier illisible"
                    IFS= read -r WEBHOOK_NEW < "$2" || [[ -n "$WEBHOOK_NEW" ]] || die "--webhook-file : fichier vide"; shift;;
    --with-mail) WITH_MAIL=true;;
    --remove) REMOVE=true;;
    --keep-log) KEEP_LOG=true;;
    --purge-packages) PURGE_PKGS=true;;
    -h|--help) usage; exit 0;;
    *) usage >&2; die "Option inconnue : $1";;
  esac
  shift
done
(( EUID == 0 )) || die "Lance en root (sudo)."

FILES_DIR="$(cd -- "$(dirname -- "$0")" && pwd)/files"
BIN=/usr/local/bin
LIB=/usr/local/lib/ssh-notify
ETC=/etc/ssh-notify
STATE=/var/lib/ssh-notify
SYSTEMD=/etc/systemd/system
PAM_FILE=/etc/pam.d/sshd
ENV_PATH="$ETC/.env"
LOGROTATE_CONF=/etc/logrotate.d/ssh-notify
PAM_LINE='session optional pam_exec.so type=open_session quiet seteuid /usr/local/bin/ssh-notify.sh'

has_cmd(){ command -v "$1" >/dev/null 2>&1; }

# shellcheck source=files/ssh-notify-common.sh
. "$FILES_DIR/ssh-notify-common.sh" || die "Manquant : $FILES_DIR/ssh-notify-common.sh"   # valid_webhook, load_config
[[ -z "$WEBHOOK_NEW" ]] || valid_webhook "$WEBHOOK_NEW" || die "URL de webhook Discord invalide."

# pkg install|remove paquet…
pkg(){
  local action="$1"; shift
  if has_cmd apt-get; then
    export DEBIAN_FRONTEND=noninteractive
    if [[ "$action" == install ]]; then apt-get update -q && apt-get install -qy --no-install-recommends "$@"
    else apt-get remove --purge -qy "$@"; fi
  elif has_cmd dnf;    then dnf "$action" -y "$@"
  elif has_cmd yum;    then yum "$action" -y "$@"
  elif has_cmd zypper; then zypper --non-interactive "$action" "$@"
  elif has_cmd pacman; then
    # Pas de -Sy : une mise à jour partielle peut casser Arch.
    if [[ "$action" == install ]]; then pacman -S --needed --noconfirm "$@"; else pacman -Rs --noconfirm "$@"; fi
  elif has_cmd apk; then
    if [[ "$action" == install ]]; then apk add --no-cache "$@"; else apk del "$@"; fi
  else echo "⚠️  Gestionnaire de paquets non détecté." >&2; return 1; fi
}
# Mémorise ce qui a été ajouté, pour ne jamais purger un paquet déjà présent avant nous.
pkg_present(){
  if   has_cmd dpkg-query; then [[ "$(dpkg-query -W -f '${db:Status-Status}' "$1" 2>/dev/null)" == installed ]]
  elif has_cmd rpm;    then rpm -q "$1" >/dev/null 2>&1
  elif has_cmd pacman; then pacman -Q "$1" >/dev/null 2>&1
  elif has_cmd apk;    then apk info -e "$1" >/dev/null 2>&1
  else return 1; fi
}
install_pkg(){
  local before=false; if pkg_present "$1"; then before=true; fi
  pkg install "$1" 9>&- || return 1
  if $before; then return 0; fi
  grep -qxF "$1" "$STATE/packages" 2>/dev/null || echo "$1" >> "$STATE/packages"
}

# Réécrit le fichier PAM sans nos lignes (et avec la nouvelle si $1 est donné), de façon atomique.
write_pam(){
  local tmp; tmp="$(mktemp "$STATE/pam.XXXXXX")"
  awk '$0 == "# SSH-Notify" || (!/^[[:space:]]*#/ && /pam_exec\.so/ && /\/usr\/local\/bin\/ssh-notify\.sh/) {next} {print}' \
    "$PAM_FILE" > "$tmp"
  if [[ -n "${1:-}" ]]; then printf '# SSH-Notify\n%s\n' "$1" >> "$tmp"; fi
  if ! cmp -s "$tmp" "$PAM_FILE"; then
    # Ne remplace jamais une sauvegarde saine par un fichier contenant déjà notre hook.
    if [[ ! -e "$STATE/pam-sshd.bak" ]] || ! grep -q 'ssh-notify\.sh' "$PAM_FILE"; then
      cp -a "$PAM_FILE" "$STATE/pam-sshd.bak"
    fi
    # cp -a puis cat : conserve propriétaire, mode et contexte SELinux avant le mv atomique.
    cp -a "$PAM_FILE" "$PAM_FILE.ssh-notify.tmp"
    cat "$tmp" > "$PAM_FILE.ssh-notify.tmp"
    mv -f "$PAM_FILE.ssh-notify.tmp" "$PAM_FILE"
  fi
  rm -f "$tmp"
}

# Valeur passée par l'environnement : ni sed à échapper, ni secret dans `ps`.
save_webhook(){
  local tmp; tmp="$(mktemp "$ETC/.env.XXXXXX")"
  NEW="$1" awk '/^[[:space:]]*WEBHOOK[[:space:]]*=/ {if (!d++) print "WEBHOOK=\"" ENVIRON["NEW"] "\""; next} {print}
    END {if (!d) print "WEBHOOK=\"" ENVIRON["NEW"] "\""}' "$ENV_PATH" > "$tmp"
  chmod 0600 "$tmp"; mv -f "$tmp" "$ENV_PATH"
  echo "✅ Webhook enregistré dans $ENV_PATH"
}

has_webhook(){ grep -qE '^[[:space:]]*WEBHOOK[[:space:]]*=[[:space:]]*"?[^"[:space:]]' "$ENV_PATH"; }

# Copie puis renommage : le hook actif n'est jamais à moitié écrit.
put(){ install -m "$1" "$2" "$3.new" && mv -f "$3.new" "$3"; }

# Une seule installation ou désinstallation à la fois.
if has_cmd flock; then
  exec 9>/run/ssh-notify-install.lock
  flock -n 9 || die "Une autre installation ou désinstallation est en cours."
fi
install -d -m 0700 "$STATE"

if $REMOVE; then
  echo "🔎 Désinstallation…"
  # Le hook PAM d'abord : sshd ne doit jamais appeler un script absent.
  [[ ! -f "$PAM_FILE" ]] || write_pam
  if has_cmd systemctl; then systemctl disable --now ssh-notify-weekly.timer >/dev/null 2>&1 || true; fi
  rm -f "$SYSTEMD/ssh-notify-weekly.timer" "$SYSTEMD/ssh-notify-weekly.service"
  if has_cmd systemctl; then systemctl daemon-reload >/dev/null 2>&1 || true; fi
  rm -f "$BIN/ssh-notify.sh" "$BIN/ssh-notify-report.sh" "$LOGROTATE_CONF" /etc/profile.d/ssh-notify.sh
  rm -rf "$LIB" "$ETC" /run/ssh-notify
  $KEEP_LOG || rm -f /var/log/ssh-notify.log* /var/log/ssh-notify.debug.log*
  if $PURGE_PKGS && [[ -s "$STATE/packages" ]]; then
    mapfile -t added < "$STATE/packages"
    if ! pkg remove "${added[@]}" 9>&-; then
      rm -f "$STATE"/pam*
      die "Paquets non supprimés : ${added[*]}. Relancez avec --remove --purge-packages."
    fi
  fi
  rm -rf "$STATE"
  echo "🧹 Désinstallation terminée."
  exit 0
fi

for f in ssh-notify.sh ssh-notify-common.sh ssh-notify-report.sh ssh-notify-weekly.service ssh-notify-weekly.timer .env.example ssh-notify.logrotate; do
  [[ -f "$FILES_DIR/$f" ]] || die "Manquant : $FILES_DIR/$f"
done
[[ -f "$PAM_FILE" ]] || die "$PAM_FILE introuvable : sshd avec PAM est requis."

for c in curl jq; do has_cmd "$c" || install_pkg "$c" || die "Installation de $c impossible."; done
ca=false
for f in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/ca-bundle.pem /etc/ssl/cert.pem; do
  if [[ -s "$f" ]]; then ca=true; fi
done
$ca || install_pkg ca-certificates || die "Installation des certificats CA impossible."
if $WITH_MAIL && ! has_cmd sendmail && ! has_cmd mail; then
  mail_pkg="mailx"; if has_cmd apt-get; then mail_pkg=mailutils; fi
  install_pkg "$mail_pkg" || echo "⚠️  Client mail non installé : configurez-en un manuellement." >&2
fi

install -d -m 0700 "$ETC"
install -d -m 0755 "$LIB"
put 0644 "$FILES_DIR/ssh-notify-common.sh" "$LIB/common.sh"
for f in ssh-notify.sh ssh-notify-report.sh; do put 0755 "$FILES_DIR/$f" "$BIN/$f"; done
[[ -f "$ENV_PATH" ]] || install -m 0600 "$FILES_DIR/.env.example" "$ENV_PATH"
chown root:root "$ENV_PATH"; chmod 0600 "$ENV_PATH"

if [[ -z "$WEBHOOK_NEW" ]] && ! $ASSUME_Y && [[ -t 0 && -t 1 ]] && ! has_webhook; then
  read -rsp "URL du webhook Discord (saisie masquée, vide pour ignorer) : " WEBHOOK_NEW || true; echo
  [[ -z "$WEBHOOK_NEW" ]] || valid_webhook "$WEBHOOK_NEW" || die "URL de webhook Discord invalide. Relancez l'installateur."
fi
[[ -z "$WEBHOOK_NEW" ]] || save_webhook "$WEBHOOK_NEW"

for l in /var/log/ssh-notify.log /var/log/ssh-notify.debug.log; do
  touch "$l"; chown root:root "$l"; chmod 0640 "$l"
done
install -d -m 0755 "$(dirname "$LOGROTATE_CONF")"
install -m 0644 "$FILES_DIR/ssh-notify.logrotate" "$LOGROTATE_CONF"

if has_cmd systemctl; then
  install -m 0644 "$FILES_DIR/ssh-notify-weekly.service" "$FILES_DIR/ssh-notify-weekly.timer" "$SYSTEMD/"
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl enable --now ssh-notify-weekly.timer >/dev/null 2>&1 || echo "⚠️  Timer hebdomadaire non activé." >&2
fi

# Hook PAM en dernier : tout ce qu'il appelle est en place. Remplace aussi l'ancienne ligne.
write_pam "$PAM_LINE"

echo "✅ Installation terminée."
echo "• Config :    $ENV_PATH"
echo "• Sauvegarde PAM : $STATE/pam-sshd.bak"
load_config "$ENV_PATH"
if [[ -z "$WEBHOOK" ]]; then echo "⚠️  Aucun webhook défini : journal CSV seulement."
elif ! valid_webhook "$WEBHOOK"; then echo "⚠️  Webhook non Discord dans $ENV_PATH : aucune notification ne sera envoyée."; fi
