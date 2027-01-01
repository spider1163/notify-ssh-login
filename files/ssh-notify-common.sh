# shellcheck shell=bash
# shellcheck disable=SC2034,SC2016  # variables lues par les scripts appelants ; $(…) littéral voulu
# SSH-Notify — fonctions partagées. Fichier sourcé, jamais exécuté.

CONFIG_FILE="/etc/ssh-notify/.env"

set_defaults(){
  BOTNAME="SSH-Notify"; AVATAR_URL=""; WEBHOOK=""
  ONLY_ROOT=false; EXCLUDE_USERS=""; NOTIFY_MODE="interactive"; DETECT_SECS=10
  QUIET_HOURS=""; GEOIP_METHOD="auto"
  LOCAL_POLICY="label"; LOCAL_GEOIP=false; SHOW_IFACE_LOCAL=true
  TIMEOUT_SECS=8; RETRY_COUNT=2; DEDUP_WINDOW_SECS=10
  MAIL_TO=""; MAIL_FROM='ssh-notify@$(hostname -f)'; MAIL_SUBJECT="[SSH-Notify] Rapport hebdomadaire"
  LOG_FILE="/var/log/ssh-notify.log"; DEBUG_LOG="/var/log/ssh-notify.debug.log"; DEBUG=false
}

log_debug(){
  [[ "$DEBUG" == true ]] || return 0
  printf '%s | %s\n' "$(date +'%F %T')" "$(clean "$*")" >> "$DEBUG_LOG" 2>/dev/null || true
}

# Échecs à signaler même sans DEBUG : journal système.
log_warn(){ log_debug "$*"; logger -t ssh-notify -p auth.warning -- "$*" 2>/dev/null || true; }

# Retire caractères de contrôle et accents graves (injection de log / markdown).
clean(){ local s="${1//[[:cntrl:]]/ }"; printf '%s' "${s//\`/}"; }

# Champ CSV : pas de séparateur, pas de formule de tableur.
csv_field(){
  local s; s="$(clean "$1")"; s="${s//,/ }"; s="${s//\"/}"
  [[ "$s" == [=+@-]* ]] && s="'$s"
  printf '%s' "$s"
}

# Lit KEY=VALUE sans jamais exécuter le fichier (pas de `source`).
load_config(){
  local file="${1:-$CONFIG_FILE}" line key val min max
  set_defaults
  if [[ -r "$file" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line%$'\r'}"
      [[ "$line" =~ ^[[:space:]]*([A-Z_]+)[[:space:]]*=[[:space:]]*(.*)$ ]] || continue
      key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
      if   [[ "$val" =~ ^\"([^\"]*)\" ]]; then val="${BASH_REMATCH[1]}"
      elif [[ "$val" =~ ^\'([^\']*)\' ]]; then val="${BASH_REMATCH[1]}"
      else val="${val%%[[:space:]]#*}"; val="${val%"${val##*[![:space:]]}"}"; fi
      case "$key" in
        BOTNAME|AVATAR_URL|WEBHOOK|ONLY_ROOT|EXCLUDE_USERS|NOTIFY_MODE|DETECT_SECS|QUIET_HOURS|\
        GEOIP_METHOD|LOCAL_POLICY|LOCAL_GEOIP|SHOW_IFACE_LOCAL|TIMEOUT_SECS|RETRY_COUNT|\
        DEDUP_WINDOW_SECS|MAIL_TO|MAIL_FROM|MAIL_SUBJECT|LOG_FILE|DEBUG_LOG|DEBUG)
          printf -v "$key" '%s' "$val" ;;
      esac
    done < "$file"
  fi
  # Entiers « nom défaut min max » : hors bornes, retour au défaut (0 = illimité pour curl).
  while read -r key val min max; do
    if [[ "${!key}" =~ ^[0-9]{1,4}$ ]] && (( 10#${!key} >= min && 10#${!key} <= max )); then
      printf -v "$key" '%d' "$((10#${!key}))"
    else printf -v "$key" '%s' "$val"; fi
  done <<< "DETECT_SECS 10 1 300
TIMEOUT_SECS 8 1 60
RETRY_COUNT 2 0 10
DEDUP_WINDOW_SECS 10 0 3600"
  mkdir -p "$(dirname "$LOG_FILE")" "$(dirname "$DEBUG_LOG")" 2>/dev/null || true
}

# Seule substitution admise, pour rester compatible avec les .env existants.
expand_hostname(){ printf '%s' "${1//'$(hostname -f)'/$2}"; }

is_ipv4(){
  local o
  [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for o in "${BASH_REMATCH[@]:1}"; do (( 10#$o <= 255 )) || return 1; done
}
is_ip(){ is_ipv4 "$1" || [[ "$1" == *:*:* && "$1" =~ ^[0-9A-Fa-f:.]{2,45}$ ]]; }

# private | cgnat | public
ip_class(){
  local ip="${1,,}"
  ip="${ip#::ffff:}"   # IPv4 encapsulée dans une IPv6
  case "$ip" in
    10.*|127.*|192.168.*|169.254.*) echo private; return;;
    ::1|fe[89ab]?:*|f[cd]??:*)      echo private; return;;
  esac
  if   [[ "$ip" =~ ^172\.(1[6-9]|2[0-9]|3[01])\. ]]; then echo private
  elif [[ "$ip" =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]]; then echo cgnat
  else echo public; fi
}

# within_quiet_hours "23-6" [heure]
within_quiet_hours(){
  [[ "$1" =~ ^([0-9]{1,2})-([0-9]{1,2})$ ]] || return 1
  local h1=$((10#${BASH_REMATCH[1]} % 24)) h2=$((10#${BASH_REMATCH[2]} % 24)) now
  now=$((10#${2:-$(date +%H)}))
  if (( h1 <= h2 )); then (( now >= h1 && now < h2 )); else (( now >= h1 || now < h2 )); fi
}

# L'API Discord sans version retombe sur une version dépréciée : on fixe la v10.
normalize_webhook(){ printf '%s' "${1/#"${1%%/api/webhooks/*}/api/webhooks/"/"${1%%/api/webhooks/*}/api/v10/webhooks/"}"; }

# Seules les adresses de webhook Discord sont acceptées : aucune donnée ne part ailleurs.
valid_webhook(){
  [[ "$1" =~ ^https://((ptb|canary)\.)?discord(app)?\.com/api/(v[0-9]+/)?webhooks/[0-9]+/[A-Za-z0-9_-]+(\?thread_id=[0-9]+)?$ ]]
}

# post_webhook <json> — l'URL (secrète) et le contenu n'apparaissent jamais dans `ps`.
post_webhook(){
  local url
  valid_webhook "$WEBHOOK" || { log_warn "discord: WEBHOOK refusé, ce n'est pas une URL de webhook Discord"; return 1; }
  url="$(normalize_webhook "$WEBHOOK")"
  curl -q --config <(printf 'url = "%s"\n' "$url") \
    --proto '=https' --tlsv1.2 --silent --fail --output /dev/null \
    --max-time "$TIMEOUT_SECS" --retry "$RETRY_COUNT" --retry-connrefused --retry-max-time 60 \
    --header 'Content-Type: application/json' --data-binary @- <<<"$1"
}
