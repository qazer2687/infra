#!/usr/bin/env bash
set -euo pipefail

REPO='sftp:alex@100.89.124.24:/mnt/backups/fern/restic'
PASSFILE='/run/secrets/restic-password'

restic -r "$REPO" --password-file "$PASSFILE" check --read-data
