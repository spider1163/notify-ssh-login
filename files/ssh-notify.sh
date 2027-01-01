#!/bin/bash -p
# SSH-Notify — hook PAM open_session pour sshd.
# `-p` : ignore BASH_ENV et les fonctions venant de l'environnement PAM.
# Ne bloque jamais la connexion : le travail est fait en arrière-plan, sortie toujours 0.
set -uo pipefail
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
umask 077

[[ "${PAM_SERVICE:-}" == sshd && "${PAM_TYPE:-}" == open_session ]] || exit 0

# shellcheck source=files/ssh-notify-common.sh
. /usr/local/lib/ssh-notify/common.sh || exit 0
load_config "$CONFIG_FILE"

USER_NAME="$(clean "${PAM_USER:-unknown}")"
SSHD_PID="$PPID"
CACHE_DIR="/run/ssh-notify"

[[ "$ONLY_ROOT" == true && "$USER_NAME" != root ]] && exit 0
read -ra excluded <<<"$EXCLUDE_USERS"
for u in ${excluded[@]+"${excluded[@]}"}; do [[ "$USER_NAME" == "$u" ]] && exit 0; done

# IP : sshd la donne dans SSH_CONNECTION ; PAM_RHOST peut être un nom si UseDNS=yes.
SSH_IP="${SSH_CONNECTION:-}"; SSH_IP="${SSH_IP%% *}"
is_ip "$SSH_IP" || SSH_IP="$(clean "${PAM_RHOST:-}")"
[[ -n "$SSH_IP" ]] || { log_debug "exit: IP absente"; exit 0; }

# PAM s'ouvre AVANT que le client demande un terminal : impossible de savoir ici si
# la session est interactive. sshd l'affiche ensuite dans le titre de son processus
# (« sshd: user@pts/0 », ou « user@notty » pour scp/sftp/rsync/commande).
# Affiche le tty et renvoie 0 ; renvoie 1 si non interactif.
detect_tty(){
  local children="/proc/$SSHD_PID/task/$SSHD_PID/children" pid pids title n=0 end=$((SECONDS + DETECT_SECS))
  # Détection impossible : mieux vaut notifier que rater une connexion.
  [[ -r "$children" ]] || { [[ -d "/proc/$SSHD_PID" ]] && echo "inconnu"; return; }
  while (( SECONDS <= end )) && [[ -d "/proc/$SSHD_PID" ]]; do
    pids=""; { read -r pids < "$children"; } 2>/dev/null
    for pid in $SSHD_PID $pids; do
      title=""; { IFS= read -r -d '' title < "/proc/$pid/cmdline"; } 2>/dev/null
      if [[ "$title" =~ ^sshd[a-z-]*:\ .*@((pts/|tty)[A-Za-z0-9/]+) ]]; then
        echo "${BASH_REMATCH[1]}"; return 0
      fi
    done
    # Serré au début pour voir les sessions brèves, puis économe.
    if (( ++n < 100 )); then sleep 0.01; else sleep 0.2; fi
  done
  return 1
}

# 0 si cette session a déjà été signalée dans la fenêtre anti-doublon.
is_duplicate(){
  (( DEDUP_WINDOW_SECS > 0 )) || return 1
  local hash now last=0
  install -d -m 0700 "$CACHE_DIR" 2>/dev/null || return 1
  hash="$(printf '%s' "$1" | sha256sum)"; FLAG="$CACHE_DIR/${hash%% *}"
  find "$CACHE_DIR" -type f -mmin +1440 -delete 2>/dev/null
  exec 9>>"$FLAG" || return 1
  flock 9 2>/dev/null
  printf -v now '%(%s)T' -1
  read -r last < "$FLAG"; [[ "$last" =~ ^[0-9]+$ ]] || last=0
  (( now - last < DEDUP_WINDOW_SECS )) && return 0
  echo "$now" > "$FLAG"; exec 9>&-
  return 1
}

geoip_query(){ # <url> <filtre jq>
  local out
  out="$(curl -q --proto '=https' --tlsv1.2 --silent --fail --max-time "$TIMEOUT_SECS" --max-filesize 65536 "$1" \
    | jq -er "[$2] | if all(. == null) then empty else map((. // \"Unknown\") | tostring | gsub(\"[\\u0000-\\u001f]\";\" \") | .[0:100]) | join(\"\\u001f\") end" 2>/dev/null)" || return 1
  [[ -n "$out" ]] || return 1
  IFS=$'\x1f' read -r ISP COUNTRY CITY <<<"$out"
}
geoip_lookup(){
  is_ip "$SSH_IP" || return 1
  if [[ "$GEOIP_METHOD" != ipinfo ]]; then
    geoip_query "https://ipapi.co/$SSH_IP/json/" '.org, (.country_name // .country), .city' && return 0
    [[ "$GEOIP_METHOD" == ipapi ]] && return 1
  fi
  geoip_query "https://ipinfo.io/$SSH_IP/json" '.org, .country, .city'
}

build_payload(){
  local desc
  desc="**Détails**
🔌 Type: $CONN_TYPE
👤 Utilisateur: \`$USER_NAME\`
🖥️ Hôte: \`$(hostname -s)\`
🕐 Connexion: \`$TS_LOCAL\`
🖲️ TTY: \`$TTY_NAME\`"
  [[ -n "$IFACE_INFO" ]] && desc+=$'\n'"🔧 $IFACE_INFO"
  desc+="

**Adresse IP**
📡 IP: \`$SSH_IP\`
🌎 Pays: \`$(clean "$COUNTRY")\`
🏙️ Ville: \`$(clean "$CITY")\`
📠 ISP: \`$(clean "$ISP")\`"
  jq -n --arg name "$BOTNAME" --arg icon "$AVATAR_URL" --arg title "$TITLE" \
    --arg desc "$desc" --arg ts "$TS_ISO" --argjson color "$EMBED_COLOR" '
    (if $icon == "" then {} else {icon_url:$icon} end) as $i
    | {username:$name, allowed_mentions:{parse:[]},
       embeds:[{color:$color, title:$title, description:$desc, timestamp:$ts,
                author:({name:$name}+$i), footer:({text:$name}+$i)}
               + (if $icon == "" then {} else {thumbnail:{url:$icon}} end)]}
    + (if $icon == "" then {} else {avatar_url:$icon} end)'
}

worker(){
  local class route
  TS_ISO="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"; TS_LOCAL="$(date +'%F %T')"
  TITLE="SSH Login (interactive)"
  if ! TTY_NAME="$(detect_tty)"; then
    [[ "$NOTIFY_MODE" == all ]] || { log_debug "exit: non interactif ($USER_NAME, $SSH_IP)"; return; }
    TTY_NAME="aucun"; TITLE="SSH Login (non interactive)"
  fi

  ISP="Unknown"; COUNTRY="Unknown"; CITY="Unknown"; IFACE_INFO=""
  class="$(ip_class "$SSH_IP")"
  case "$class" in
    private) CONN_TYPE="LAN (privé)";      EMBED_COLOR=9807270;;
    cgnat)   CONN_TYPE="Public (CGNAT)";   EMBED_COLOR=10181046;;
    *)       CONN_TYPE="Internet (public)"; EMBED_COLOR=12976176;;
  esac
  if [[ "$class" == private && "$LOCAL_GEOIP" != true ]]; then
    ISP="Réseau local"; COUNTRY="Local"; CITY="LAN"
  elif [[ "$GEOIP_METHOD" != none ]]; then
    geoip_lookup || log_warn "geoip: échec pour $SSH_IP"
  fi
  [[ "$class" == cgnat && "$ISP" == Unknown ]] && ISP="CGNAT (souvent accès mobile/box)"
  if [[ "$class" == private && "$SHOW_IFACE_LOCAL" == true ]] && is_ip "$SSH_IP"; then
    route="$(ip -o route get "$SSH_IP" 2>/dev/null)"
    [[ "$route" =~ \ dev\ ([^ ]+) ]] && IFACE_INFO="iface ${BASH_REMATCH[1]}"
    [[ "$route" =~ \ src\ ([^ ]+) ]] && IFACE_INFO+=", src ${BASH_REMATCH[1]}"
  fi

  printf '%s,%s,%s,%s,%s,%s,%s\n' "$TS_ISO" "$(csv_field "$USER_NAME")" \
    "$(hostname -f 2>/dev/null || hostname)" "$(csv_field "$SSH_IP")" \
    "$(csv_field "$COUNTRY")" "$(csv_field "$CITY")" "$(csv_field "$ISP")" >> "$LOG_FILE" \
    || log_warn "journal: échec d'écriture dans $LOG_FILE"

  [[ -n "$WEBHOOK" ]] || { log_debug "discord: WEBHOOK vide"; return; }
  within_quiet_hours "$QUIET_HOURS" && { log_debug "discord: heures muettes"; return; }
  [[ "$class" == private && "$LOCAL_POLICY" == mute ]] && { log_debug "discord: LAN muet"; return; }
  is_duplicate "$USER_NAME|$SSH_IP|$TTY_NAME" && { log_debug "discord: doublon"; return; }
  if post_webhook "$(build_payload)"; then log_debug "discord: OK"
  else
    # Une alerte non remise ne doit pas étouffer la suivante.
    rm -f "${FLAG:-}"; log_warn "discord: échec de l'envoi ($USER_NAME, $SSH_IP)"
  fi
}

worker </dev/null >/dev/null 2>&1 &
exit 0
