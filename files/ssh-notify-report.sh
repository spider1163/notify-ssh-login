#!/bin/bash -p
# SSH-Notify — rapport des 7 derniers jours (Discord et/ou e-mail).
set -uo pipefail
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
umask 077

# shellcheck source=files/ssh-notify-common.sh
. /usr/local/lib/ssh-notify/common.sh || exit 1
load_config "$CONFIG_FILE"
[[ -n "$WEBHOOK$MAIL_TO" ]] || exit 0

since="$(date -u -d '7 days ago' +'%Y-%m-%dT%H:%M:%SZ')"
host="$(hostname -f 2>/dev/null || hostname)"

# Inclut les archives : logrotate tourne aussi chaque semaine, le journal courant ne suffit pas.
entries="$(find "$(dirname "$LOG_FILE")" -maxdepth 1 -type f -name "$(basename "$LOG_FILE")*" -mtime -8 \
  -exec gzip -cdf {} + | awk -F, -v since="$since" 'NF >= 4 && $1 "" >= since "" {print $1 "," $2 "," $4}' | sort)"
total=0; [[ -n "$entries" ]] && total="$(wc -l <<<"$entries")"

top(){ # <colonne> — 5 valeurs les plus fréquentes, « nombre valeur »
  [[ -n "$entries" ]] && cut -d, -f"$1" <<<"$entries" | sort | uniq -c | sort -k1,1nr | head -n 5
}
top_ip="$(top 3)"; top_user="$(top 2)"
fmt(){ awk -v pre="$2" -v q="$3" 'NF {printf "%s%s%s%s (%s)\n", pre, q, $2, q, $1}' <<<"$1"; }

status=0
if [[ -n "$MAIL_TO" ]]; then
  from="$(expand_hostname "$MAIL_FROM" "$host")"
  body="Rapport SSH-Notify — $host
Période : 7 derniers jours
Généré : $(date +'%F %T')

Total connexions : $total

Top IP :
$(fmt "$top_ip" '  - ' '')

Top utilisateurs :
$(fmt "$top_user" '  - ' '')

Détails IP (première/dernière vue) :
$(awk -F, 'NF {if (!n[$3]++) first[$3]=$1; last[$3]=$1}
  END {for (i in n) printf "%d\t  - %s: %d hits, %s → %s\n", n[i], i, n[i], first[i], last[i]}' <<<"$entries" \
  | sort -k1,1nr | cut -f2-)"
  if command -v sendmail >/dev/null; then
    printf 'From: %s\nTo: %s\nSubject: %s\nMIME-Version: 1.0\nContent-Type: text/plain; charset=UTF-8\n\n%s\n' \
      "$from" "$MAIL_TO" "$MAIL_SUBJECT" "$body" | sendmail -t -i || status=1
  elif command -v mail >/dev/null; then
    mail -a "From: $from" -s "$MAIL_SUBJECT" "$MAIL_TO" <<<"$body" || status=1
  else
    echo "MAIL_TO est défini mais ni sendmail ni mail n'est installé" >&2; status=1
  fi
fi

if [[ -n "$WEBHOOK" ]]; then
  desc="Total: **$total** connexions (7 jours)

**Top IP**
$(fmt "$top_ip" '• ' '`')

**Top users**
$(fmt "$top_user" '• ' '`')"
  payload="$(jq -n --arg title "Rapport hebdomadaire SSH ($host)" --arg desc "$desc" \
    --arg ts "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" \
    '{allowed_mentions:{parse:[]}, embeds:[{color:3447003, title:$title, description:$desc, timestamp:$ts}]}')"
  post_webhook "$payload" || { echo "Échec de l'envoi Discord" >&2; status=1; }
fi
exit "$status"
