#!/usr/bin/env bash
# Test de bout en bout : vraie installation + vrai sshd (port 2222).
# MODIFIE LE SYSTÈME : machine jetable uniquement (CI, conteneur). Nécessite root.
# shellcheck disable=SC2317  # fonctions appelées via ok()
set -uo pipefail
[[ "${E2E_DISPOSABLE:-}" == 1 && $EUID -eq 0 ]] || { echo "Root et E2E_DISPOSABLE=1 requis (machine jetable)."; exit 2; }
cd "$(dirname "$0")/.." || exit 1
T="$(mktemp -d)"; LOG=/var/log/ssh-notify.log; ENV=/etc/ssh-notify/.env; PAM=/etc/pam.d/sshd; fail=0
ok(){ local n="$1"; shift; if "$@" >/dev/null 2>&1; then echo "ok   $n"; else echo "FAIL $n"; fail=1; fi; }
no(){ ! "$@"; }
# Attend jusqu'à 5 s : le hook écrit en arrière-plan.
lines(){ local _; for _ in {1..50}; do [[ "$(wc -l < "$LOG")" == "$1" ]] && return 0; sleep 0.1; done; return 1; }
id e2euser >/dev/null 2>&1 || useradd -m -s /bin/bash e2euser
ssh-keygen -q -t ed25519 -N '' -f "$T/key"; ssh-keygen -q -t ed25519 -N '' -f "$T/host"
cp "$T/key.pub" /etc/ssh/e2e_keys; chmod 644 /etc/ssh/e2e_keys
cp -a "$PAM" "$T/pam.orig"
mkdir -p /run/sshd
/usr/sbin/sshd -f /dev/null -p 2222 -h "$T/host" -o ListenAddress=127.0.0.1 -o UsePAM=yes -o PidFile="$T/pid" \
  -o AuthorizedKeysFile=/etc/ssh/e2e_keys -o PermitRootLogin=prohibit-password -o Subsystem="sftp internal-sftp"
trap 'kill "$(cat "$T/pid")"; grep -qs "$T" /usr/sbin/curl && rm -f /usr/sbin/curl; rm -rf "$T" /etc/ssh/e2e_keys; userdel -r e2euser 2>/dev/null' EXIT
O=(-i "$T/key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
run(){ ssh "${O[@]}" -p 2222 "$@" </dev/null; }

# Ancienne version présente : sa ligne PAM doit être remplacée, pas doublée.
printf '\n# SSH-Notify\nsession optional pam_exec.so seteuid /usr/local/bin/ssh-notify.sh\n' >> "$PAM"
W=https://discord.com/api/webhooks/1/abc
echo "$W" > "$T/hook"
ok "installation" bash ssh-notify-install.sh -y --webhook-file "$T/hook"
ok "réinstallation" bash ssh-notify-install.sh -y
ok "une seule ligne PAM" test "$(grep -c ssh-notify.sh "$PAM")" = 1
cp /var/lib/ssh-notify/pam-sshd.bak "$T/bak1"; sed -i 's/ quiet seteuid/ seteuid/' "$PAM"
bash ssh-notify-install.sh -y >/dev/null 2>&1
ok "sauvegarde PAM jamais écrasée" cmp "$T/bak1" /var/lib/ssh-notify/pam-sshd.bak
sed -i 's/^WEBHOOK=/  WEBHOOK=/' "$ENV"
ok "webhook indenté reconnu" bash -c '! bash ssh-notify-install.sh -y 2>&1 | grep "Aucun webhook"'
sed -i 's/^  WEBHOOK=/WEBHOOK=/' "$ENV"
ok "webhook conservé" grep -qx "WEBHOOK=\"$W\"" "$ENV"
ok ".env en 0600" test "$(stat -c '%a %U' "$ENV")" = "600 root"
ok "webhook invalide refusé" no bash ssh-notify-install.sh -y --webhook 'https://evil.example/x'
sed -i 's|^WEBHOOK=.*|WEBHOOK="https://evil.example/x"|' "$ENV"
ok "ancien webhook non Discord signalé" bash -c 'bash ssh-notify-install.sh -y 2>&1 | grep "non Discord"'
ok "logrotate valide" bash -c '! logrotate -d /etc/logrotate.d/ssh-notify 2>&1 | grep -i error'

printf 'GEOIP_METHOD=none\nDETECT_SECS=2\nDEBUG=true\n' > "$ENV"; : > "$LOG"
echo x > "$T/f"
scp -q "${O[@]}" -P 2222 "$T/f" e2euser@127.0.0.1:/tmp/e2e.f; echo ls | sftp -q "${O[@]}" -P 2222 e2euser@127.0.0.1 >/dev/null
scp -q -O "${O[@]}" -P 2222 "$T/f" e2euser@127.0.0.1:/tmp/e2e.f; run -T e2euser@127.0.0.1 'sleep 3.5'
ok "scp/sftp/commande ignorés" lines 0
run -tt e2euser@127.0.0.1 'sleep 1' >/dev/null; ok "terminal utilisateur signalé" lines 1
run -tt root@127.0.0.1 'sleep 1' >/dev/null;    ok "terminal root signalé" lines 2
ok "IP journalisée" grep -q 'e2euser,.*,127.0.0.1,Local,LAN' "$LOG"
echo NOTIFY_MODE=all >> "$ENV"
run -T e2euser@127.0.0.1 'sleep 3'; ok "mode all" lines 3

# curl factice (/usr/sbin précède /usr/bin dans le PATH du hook) : lent, puis en échec.
[[ ! -e /usr/sbin/curl ]] || { echo "/usr/sbin/curl existe déjà"; exit 2; }
printf '#!/bin/bash\ndate +%%s%%N >> %s/start\nsleep 3\ndate +%%s%%N >> %s/end\nexit 22\n' "$T" "$T" > /usr/sbin/curl
chmod 755 /usr/sbin/curl
printf 'WEBHOOK=https://discord.com/api/webhooks/1/abc\nLOG_FILE=/var/log/ssh-notify-e2e/sub/x.log\n' >> "$ENV"
run -tt e2euser@127.0.0.1 'sleep 0.5' >/dev/null
ok "connexion terminée pendant une requête lente" test -e "$T/start" -a ! -e "$T/end"
ok "dossier du journal créé" test -s /var/log/ssh-notify-e2e/sub/x.log
sleep 3
run -tt e2euser@127.0.0.1 'sleep 0.5' >/dev/null
ok "échec d'envoi : reconnexion non étouffée" test "$(wc -l < "$T/start")" = 2
sleep 3; rm -rf /usr/sbin/curl /var/log/ssh-notify-e2e

( flock 9; sleep 2 ) 9>/run/ssh-notify-install.lock & sleep 0.3
ok "opérations simultanées refusées" no bash ssh-notify-install.sh -y; wait $!

echo paquet-inexistant > /var/lib/ssh-notify/packages
ok "purge ratée signalée" no bash ssh-notify-remove.sh --purge-packages
ok "purge ratée : sauvegarde PAM et liste conservées" test -s /var/lib/ssh-notify/pam-sshd.bak -a -s /var/lib/ssh-notify/packages
ok "désinstallation" bash ssh-notify-remove.sh
ok "PAM sans résidu" no grep -q -i ssh-notify "$PAM"
ok "PAM : reste intact" diff -B "$T/pam.orig" "$PAM"
for f in /etc/ssh-notify /usr/local/lib/ssh-notify /usr/local/bin/ssh-notify.sh /usr/local/bin/ssh-notify-report.sh \
  /etc/logrotate.d/ssh-notify /var/lib/ssh-notify "$LOG"; do ok "supprimé : $f" no test -e "$f"; done
ok "connexion après désinstallation" run e2euser@127.0.0.1 true
exit "$fail"
