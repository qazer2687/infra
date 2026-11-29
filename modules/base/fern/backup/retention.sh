#!/usr/bin/env bash
set -euo pipefail

export KUBECONFIG=/etc/rancher/k3s/k3s.yaml

REPO='sftp:alex@100.89.124.24:/mnt/backups/fern/restic'
PASSFILE='/run/secrets/restic-password'

restic -r "$REPO" --password-file "$PASSFILE" forget --prune \
  --keep-daily 7 \
  --keep-weekly 4 \
  --keep-monthly 12 \
  --keep-yearly 2
