#!/usr/bin/env bash
# Raccourci : équivalent à « ssh-notify-install.sh --remove ».
set -euo pipefail
exec bash "$(cd -- "$(dirname -- "$0")" && pwd)/ssh-notify-install.sh" --remove "$@"
