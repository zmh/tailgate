#!/bin/bash
# Copy the built app to another Mac over ssh and launch it there.
#   scripts/deploy.sh user@my-mac-mini
#   SSH_OPTS="-i ~/.ssh/mykey -o IdentitiesOnly=yes" scripts/deploy.sh user@my-mac-mini
set -euo pipefail
cd "$(dirname "$0")/.."
HOST="${1:?usage: deploy.sh <ssh-host>}"
SSH="ssh ${SSH_OPTS:-}"
[ -d build/Tailgate.app ] || scripts/build-app.sh
# Tailgate puts shared windows back and exits on SIGTERM. (Asking it to quit with osascript can wait
# forever on a permission prompt nobody sees on a headless Mac.)
$SSH "$HOST" 'pkill -x Tailgate; for i in 1 2 3 4 5 6; do pgrep -x Tailgate >/dev/null || break; sleep 0.5; done; true'
rsync -a --delete -e "$SSH" build/Tailgate.app "$HOST:/Applications/"
$SSH "$HOST" 'open /Applications/Tailgate.app'
echo "Deployed to $HOST:/Applications/Tailgate.app"
