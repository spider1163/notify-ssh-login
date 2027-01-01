<p align="center">
<img alt="SSH-NOTIFY" src="https://i.ibb.co/JvngrD9/ssh.png" width="457" height="289" >
</p>

# SSH-Notify

**SSH-Notify** envoie une notification Discord à chaque **connexion SSH interactive** (shell) sur votre serveur — plus de spam lors des transferts **SFTP/SCP/rsync**.

* ✅ Hook **PAM `open_session`**, exécuté en arrière-plan : ne ralentit pas la connexion
* ⚙️ **Installateur / désinstalleur** (avec options)
* 🧩 **`.env`** pour toute la configuration
* 🧾 **Log CSV** + **logrotate**
* 📅 **Rapport hebdomadaire** (systemd timer + e-mail optionnel)
* 🌐 **GeoIP** configurable (auto/ipapi/ipinfo/none)
* 💤 **Heures muettes** + anti-doublon
* 🛡️ Politique **LAN** (label/mute/notify)

---

> Fork de [Samuel-Community/notify-ssh-login](https://github.com/Samuel-Community/notify-ssh-login). Voir [CHANGELOG.md](CHANGELOG.md) pour les différences.

## 🛡️ Limites à connaître

* Le mode par défaut (`NOTIFY_MODE="interactive"`) ne signale que les sessions **avec terminal**. Une commande sans terminal (`ssh -T hôte bash`), VS Code Remote, scp ou sftp ne déclenchent rien ; une session avec terminal qui dure une fraction de seconde, ou dont le terminal est demandé après `DETECT_SECS`, peut aussi passer. **Pour de la détection d'intrusion, utilisez `NOTIFY_MODE="all"`.**
* Un attaquant devenu root peut désactiver l'outil : c'est une alerte, pas une protection.
* Sauf avec `GEOIP_METHOD="none"`, les IP publiques sont envoyées à ipapi.co et/ou ipinfo.io.

---

## 📦 Dépendances

* [curl](https://curl.se)
* [jq](https://stedolan.github.io/jq/)
* bash ≥ 4.4, OpenSSH avec PAM
* (optionnel) [mailutils](https://mailutils.org/) pour l’e-mail hebdomadaire (`--with-mail`)
* (pour installer depuis Git) [git](https://git-scm.com)

Sous Debian/Ubuntu :

```bash
sudo apt update
sudo apt install -y curl jq git
```

---

## 🚀 Installation

1. Cloner le projet :

```bash
git clone https://github.com/spider1163/notify-ssh-login
cd notify-ssh-login
```

2. Lancer l’install (vous pouvez fournir le webhook en CLI ou le saisir au prompt) :

```bash
# mode interactif (posera la question si WEBHOOK vide)
sudo bash ./ssh-notify-install.sh

# ou silencieux, webhook lu dans un fichier (première ligne)
sudo bash ./ssh-notify-install.sh -y --webhook-file ./webhook.txt
```

`--webhook "URL"` reste accepté, mais expose le secret dans `ps` et l’historique du shell. Pour mettre à jour, relancez l’installateur : `.env` est conservé.

Ce que fait l’installateur :

* Copie `files/ssh-notify.sh` et `files/ssh-notify-report.sh` → `/usr/local/bin/`, et la bibliothèque commune → `/usr/local/lib/ssh-notify/`
* Ajoute le hook PAM dans `/etc/pam.d/sshd` :

  ```
  session optional pam_exec.so type=open_session quiet seteuid /usr/local/bin/ssh-notify.sh
  ```
* Crée `/etc/ssh-notify/.env` depuis `.env.example` (mode 0600)
* Installe `ssh-notify-weekly.service` + `ssh-notify-weekly.timer` (rapport chaque dimanche 06:00)
* Installe `/etc/logrotate.d/ssh-notify`

---

## ⚙️ Configuration ( `/etc/ssh-notify/.env` )

Les clés importantes :

```ini
WEBHOOK=""                  # URL de webhook Discord (toute autre adresse est refusée)
NOTIFY_MODE="interactive"   # interactive | all (toute session, scp/sftp compris)
QUIET_HOURS=""              # heures muettes, ex. "23-6" (vide = désactivé)
LOCAL_POLICY="label"        # label | mute | notify (comportement en LAN)
GEOIP_METHOD="auto"         # auto | ipapi | ipinfo | none
EXCLUDE_USERS="backup www-data"
ONLY_ROOT=false

LOG_FILE="/var/log/ssh-notify.log"
DEBUG_LOG="/var/log/ssh-notify.debug.log"
DEBUG=false                 # true pour diagnostiquer, puis remettre false

# E-mail hebdo (optionnel)
MAIL_TO=""
MAIL_FROM="ssh-notify@$(hostname -f)"
MAIL_SUBJECT="[SSH-Notify] Rapport hebdomadaire"
```

Le fichier est lu comme du texte : aucune commande n’y est exécutée (seul `$(hostname -f)` est remplacé dans `MAIL_FROM`).

* **LOCAL\_POLICY**

  * `label` : notifie et indique “LAN (privé)”
  * `mute` : **ne pas** envoyer sur Discord en LAN (log CSV conservé)
  * `notify` : notifie comme une IP publique
* **QUIET\_HOURS** : plage d’heures à **ne pas** notifier (ex. `23-6`).

---

## 🧪 Tests rapides

```bash
ssh -t localhost 'sleep 2'             # doit notifier
scp /etc/hostname localhost:/tmp/      # ne doit pas notifier (mode interactive)
```

Tests du projet :

```bash
bash tests/unit.sh                       # sans risque
sudo E2E_DISPOSABLE=1 bash tests/e2e.sh  # MODIFIE LE SYSTÈME : machine jetable uniquement
```

Vérifier les journaux :

```bash
sudo tail -n 50 /var/log/ssh-notify.log
sudo tail -n 50 /var/log/ssh-notify.debug.log
```

---

## 🔁 Rapport hebdomadaire

Un timer systemd lance `/usr/local/bin/ssh-notify-report.sh` chaque **dimanche 06:00** :

* Résumé envoyé sur Discord (si `WEBHOOK` est défini)
* Envoyé même s’il n’y a eu aucune connexion ou si le journal est absent (« 0 connexion ») : si vous ne recevez rien, c’est une panne
* Envoi e-mail si `MAIL_TO` est renseigné et un client mail installé (`--with-mail`)

Gérer le timer :

```bash
systemctl status ssh-notify-weekly.timer
systemctl list-timers | grep ssh-notify
```

---

## 🧾 Logrotate

Installé automatiquement dans `/etc/logrotate.d/ssh-notify` pour :

* ` /var/log/ssh-notify.log`
* ` /var/log/ssh-notify.debug.log`

Rotation **hebdomadaire**, 12 archives, compression activée.

Tester une rotation :

```bash
sudo logrotate -v -f /etc/logrotate.d/ssh-notify
```

---

## ❌ Désinstallation

```bash
# supprime scripts, .env, PAM, systemd, logrotate
sudo bash ./ssh-notify-install.sh --remove

# variantes
sudo bash ./ssh-notify-install.sh --remove --keep-log
sudo bash ./ssh-notify-install.sh --remove --purge-packages   # supprime seulement les paquets ajoutés par l'installateur
```

---

## 🐞 Dépannage

* Activer le debug :

  ```bash
  sudo sed -i 's/^DEBUG=.*/DEBUG=true/' /etc/ssh-notify/.env
  ```

  Puis regarder : `/var/log/ssh-notify.debug.log`

* Vérifier le hook PAM :

  ```bash
  tail -n +1 /etc/pam.d/sshd | grep -n 'ssh-notify.sh'
  ```

* Purger l’anti-doublon (si tests rapprochés) :

  ```bash
  sudo rm -f /run/ssh-notify/*
  ```

* Heures muettes actives ? Mettre `QUIET_HOURS=""` pour tester.

---

## ️👀 Aperçu

![Screenshot](https://media.tutorapide.xyz/TW770ZtD1CFC.png)

---

Fait avec 💖 par [TutoRapide](https://discord.gg/YM9XTZP)

---
