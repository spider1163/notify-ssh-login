#!/usr/bin/env bash
# Tests unitaires de la bibliothèque : ni root, ni réseau.
# shellcheck disable=SC2034,SC2016
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
# shellcheck source=files/ssh-notify-common.sh
. files/ssh-notify-common.sh
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail=0
eq(){ if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: attendu «$3», obtenu «$2»"; fail=1; fi; }
rc(){ local want="$1" name="$2"; shift 2; "$@" >/dev/null 2>&1; eq "$name" "$?" "$want"; }

cat > "$T/env" <<E
WEBHOOK="https://x/\$(touch $T/pwned)"
LOCAL_POLICY="mute"     # commentaire
DEBUG=true # commentaire
EXCLUDE_USERS='a b'
TIMEOUT_SECS=5; touch $T/pwned
RETRY_COUNT=08
PATH=/evil
BOTNAME=sans guillemets
E
old_path="$PATH"; load_config "$T/env"
rc 1 "config jamais exécutée" test -e "$T/pwned"
eq "clé inconnue ignorée" "$PATH" "$old_path"
eq "commentaire après guillemets" "$LOCAL_POLICY" mute
eq "commentaire sans guillemets" "$DEBUG" true
eq "apostrophes" "$EXCLUDE_USERS" "a b"
eq "entier invalide -> défaut" "$TIMEOUT_SECS" 8
eq "entier 08" "$RETRY_COUNT" 8
printf "TIMEOUT_SECS=0\nDETECT_SECS=9999\n" > "$T/env2"
eq "bornes" "$(load_config "$T/env2"; echo "$TIMEOUT_SECS $DETECT_SECS")" "8 10"
eq "valeur nue" "$BOTNAME" "sans guillemets"
eq "hostname compatible" "$(expand_hostname 'x@$(hostname -f)' h.tld)" x@h.tld

for c in 10.0.0.1:private 172.16.0.1:private 172.32.0.1:public 192.168.1.1:private 127.0.0.1:private \
  100.64.0.1:cgnat 100.128.0.1:public 8.8.8.8:public; do eq "classe ${c%:*}" "$(ip_class "${c%:*}")" "${c##*:}"; done
eq "classe ::1" "$(ip_class ::1)" private
eq "classe ::ffff:10.0.0.1" "$(ip_class ::ffff:10.0.0.1)" private
eq "classe fe80" "$(ip_class fe80::1)" private
eq "classe fd00" "$(ip_class FD12::1)" private
eq "classe 2001" "$(ip_class 2001:db8::1)" public
rc 0 "ip v4" is_ip 8.8.8.8;  rc 0 "ip v6" is_ip 2001:db8::1
rc 1 "ip 256" is_ip 256.1.1.1; rc 1 "nom d'hôte" is_ip evil.example; rc 1 "injection url" is_ip '1.1.1.1/../x'

rc 0 "muet 23-6 à 02h" within_quiet_hours 23-6 02; rc 0 "muet 23-6 à 23h" within_quiet_hours 23-6 23
rc 1 "muet 23-6 à 06h" within_quiet_hours 23-6 06; rc 0 "muet 08-09 à 08h" within_quiet_hours 08-09 08
rc 1 "muet vide" within_quiet_hours "" 02;         rc 1 "muet invalide" within_quiet_hours abc 02

eq "csv" "$(csv_field $'=a,b\n`c"')" "'=a b c"
eq "webhook v10" "$(normalize_webhook https://discord.com/api/webhooks/1/t)" https://discord.com/api/v10/webhooks/1/t
eq "webhook versionné" "$(normalize_webhook https://discord.com/api/v9/webhooks/1/t)" https://discord.com/api/v9/webhooks/1/t

# curl simulé : l'URL doit passer par --config, jamais par les arguments.
curl(){ printf '%s\n' "$@" > "$T/args"; cat "$3" > "$T/conf"; cat > "$T/body"; }
WEBHOOK=https://discord.com/api/webhooks/1/SECRET; post_webhook '{"a":1}'
rc 1 "secret absent des arguments" grep -q SECRET "$T/args"
rc 1 "contenu absent des arguments" grep -q '"a"' "$T/args"
eq "secret transmis à curl" "$(cat "$T/conf")" 'url = "https://discord.com/api/v10/webhooks/1/SECRET"'
eq "contenu transmis" "$(cat "$T/body")" '{"a":1}'
WEBHOOK=http://discord.com/api/webhooks/1/t; rc 1 "http refusé" post_webhook '{}'
for u in https://evil.example/api/webhooks/1/t https://discord.com.evil.example/api/webhooks/1/t \
  https://discord.com@evil.example/api/webhooks/1/t https://evil.example/?https://discord.com/api/webhooks/1/t \
  https://discord.com/autre; do WEBHOOK="$u"; rm -f "$T/args"; rc 1 "refusé : $u" post_webhook '{}'; rc 1 "  curl non appelé" test -e "$T/args"; done
for u in https://ptb.discord.com/api/webhooks/1/t https://discordapp.com/api/v10/webhooks/1/t 'https://discord.com/api/webhooks/1/t?thread_id=2'; do
  WEBHOOK="$u"; rc 0 "accepté : $u" post_webhook '{}'; done
WEBHOOK=$'https://discord.com/api/webhooks/1/t"\noutput=/etc/passwd'; rc 1 "injection config curl refusée" post_webhook '{}'
exit "$fail"
