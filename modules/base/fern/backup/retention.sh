#!/usr/bin/env bash
set -euo pipefail

export KUBECONFIG=/etc/rancher/k3s/k3s.yaml

REPO='sftp://u753441@u753441.your-storagebox.de:23/restic'
PASSFILE='/run/secrets/restic-password'
KEYFILE='/run/secrets/storagebox-key'
SFTP_OPTS=(-o "sftp.args=-i $KEYFILE -o BatchMode=yes -o ServerAliveInterval=60 -o ServerAliveCountMax=5")

restic -r "$REPO" --password-file "$PASSFILE" "${SFTP_OPTS[@]}" forget --prune \
  --keep-daily 7 \
  --keep-weekly 4 \
  --keep-monthly 12 \
  --keep-yearly 2