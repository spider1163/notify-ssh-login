# Changelog

## Non publié (fork)

### Corrigé
- SCP, SFTP et rsync déclenchaient une notification : `SSH_TTY` et `SSH_ORIGINAL_COMMAND` n'existent pas au stade PAM. Le terminal est maintenant détecté via le processus sshd.
- Le fichier logrotate contenait les commandes shell servant à le créer.
- Les IP du réseau local étaient étiquetées « Public (CGNAT) ».
- Le rapport hebdomadaire ignorait les journaux déjà archivés par logrotate.
- La désinstallation pouvait effacer la fin de `/etc/pam.d/sshd` si la ligne du hook avait été modifiée.
- `--purge-packages` supprimait curl et jq même s'ils étaient là avant l'installation.

### Sécurité
- L'URL du webhook et le contenu n'apparaissent plus dans la liste des processus.
- `.env` est analysé comme du texte au lieu d'être exécuté en root ; droits 0600.
- `bash -p` : l'environnement PAM ne peut plus injecter de code via `BASH_ENV`.
- HTTPS et TLS 1.2 minimum ; IP validées. Seules les URL de webhook Discord sont acceptées, même écrites à la main dans `.env` (les relais ne fonctionnent plus).
- Données externes (GeoIP) nettoyées avant le journal CSV et Discord ; mentions désactivées.
- IPv6 locales reconnues, donc plus envoyées aux services GeoIP.
- Service systemd isolé, CI avec actions épinglées par SHA.

### Modifié
- Notification en arrière-plan : un Discord ou GeoIP lent ne retarde plus la connexion.
- API Discord v10 au lieu de la version implicite, dépréciée.
- L'anti-doublon ne supprime plus que la notification, pas la ligne du journal.
- `QUIET_HOURS` vide par défaut (auparavant 23 h – 6 h). Les `.env` existants sont conservés.
- Le rapport hebdomadaire est envoyé même sans journal ou sans connexion (« 0 connexion ») : son absence signale une panne.
- Client mail installé seulement avec `--with-mail`.

### Ajouté
- `NOTIFY_MODE=all`, `DETECT_SECS`, `--webhook-file`, tests unitaires et de bout en bout.
