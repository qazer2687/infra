#!/usr/bin/env bash
set -euo pipefail

export KUBECONFIG=/etc/rancher/k3s/k3s.yaml

REPO='sftp://u753441@u753441.your-storagebox.de:23/restic'
PASSFILE='/run/secrets/restic-password'
KEYFILE='/run/secrets/storagebox-key'
WEBHOOKFILE='/run/secrets/discord-webhook'
SFTP_OPTS=(-o "sftp.args=-i $KEYFILE -o BatchMode=yes -o ServerAliveInterval=60 -o ServerAliveCountMax=5")
NAMESPACES=(apps media radio infra)
WINDOW_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
WINDOW_EPOCH="$(date -u +%s)"
RUN_ID="$(date -u +%Y%m%d-%H%M%S)"
BACKUP_JOB="fern-backup-$RUN_ID"
WORKDIR="$(mktemp -d)"
FAILED_REASON=''
CLEANUP_RC=0
CLEANUP_REASON=''
BACKUP_SIZE_BYTES=''
BACKUP_DURATION_SECONDS=''
BACKUP_ADDED_BYTES=''
BACKUP_FILES_SUMMARY=''
DESTINATION=''
STATUS_FILE='/mnt/storage/data/.backup-status.json'

TOTAL_TIMEOUT=${TOTAL_TIMEOUT:-10800}
DETACH_TIMEOUT=${DETACH_TIMEOUT:-600}
LONGHORN_BACKUP_TIMEOUT=${LONGHORN_BACKUP_TIMEOUT:-900}
POD_TERMINATION_TIMEOUT=${POD_TERMINATION_TIMEOUT:-280}
RESTORE_TIMEOUT=${RESTORE_TIMEOUT:-600}
KUBECTL_REQUEST_TIMEOUT=${KUBECTL_REQUEST_TIMEOUT:-30s}
TOTAL_DEADLINE=$((WINDOW_EPOCH + TOTAL_TIMEOUT))

format_duration() {
  awk -v seconds="${1:-}" 'BEGIN {
    if (seconds == "") { printf "n/a"; exit }
    seconds = int(seconds + 0)
    if (seconds < 60) printf "%ds", seconds
    else if (seconds < 3600) printf "%dm %ds", int(seconds / 60), seconds % 60
    else printf "%dh %dm %ds", int(seconds / 3600), int((seconds % 3600) / 60), seconds % 60
  }'
}

format_size() {
  awk -v bytes="${1:-}" 'BEGIN {
    if (bytes == "") { printf "n/a"; exit }
    bytes += 0
    split("B KB MB GB TB PB", units, " ")
    i = 1
    while (bytes >= 1024 && i < 6) { bytes /= 1024; i++ }
    if (bytes >= 10) {
      value = sprintf("%.0f", bytes)
    } else {
      value = sprintf("%.1f", bytes)
      sub(/\.0$/, "", value)
    }
    printf "%s %s", value, units[i]
  }'
}

kubectl() {
  command kubectl --request-timeout="${KUBECTL_REQUEST_TIMEOUT}" "$@"
}

resolve_destination() {
  local repo_host resolved
  repo_host="${REPO#*@}"
  repo_host="${repo_host%%:*}"

  resolved="$repo_host"
  if [ -r /etc/ssh/ssh_known_hosts ]; then
    resolved="$(
      awk -v host="$repo_host" '
        {
          n = split($1, names, ",")
          for (i = 1; i <= n; i++) {
            if (names[i] == host) {
              for (j = 1; j <= n; j++) {
                if (names[j] != host) {
                  print names[j]
                  exit
                }
              }
            }
          }
        }
      ' /etc/ssh/ssh_known_hosts
    )"
    [ -n "$resolved" ] || resolved="$repo_host"
  fi
  DESTINATION="$resolved"
}

resolve_destination

fail() {
  FAILED_REASON="$1"
  printf '%s\n' "$FAILED_REASON" > "$WORKDIR/reason"
  printf 'ERROR: %s\n' "$FAILED_REASON" >&2
  exit 1
}

trap 'rm -rf "$WORKDIR"' EXIT

exec 9>/run/fern-restic.lock
flock -n 9 || fail 'another backup/retention/check is running'

notify() {
  local status="$1"
  local message="$2"
  local title color reason total scanned added files fields payload

  [ -r "$WEBHOOKFILE" ] || return 0

  case "$status" in
    success)
      title='Backup Job [COMPLETED]'
      color=5763719
      reason=''
      ;;
    failure)
      title='Backup Job [FAILED]'
      color=15548997
      reason="$message"
      ;;
    start)
      title='Backup Job [STARTED]'
      color=3447003
      reason=''
      ;;
    *)
      title="$message"
      color=3447003
      reason=''
      ;;
  esac

  total="$(format_duration "$(( $(date +%s) - WINDOW_EPOCH ))")"
  scanned="$(format_size "$BACKUP_SIZE_BYTES")"
  added="$(format_size "$BACKUP_ADDED_BYTES")"
  files="$BACKUP_FILES_SUMMARY"

  fields="$(jq -n \
    --arg host 'fern' \
    --arg destination "$DESTINATION" \
    --arg status "$status" \
    --arg duration "$total" \
    --arg scanned "$scanned" \
    --arg added "$added" \
    --arg files "$files" \
    --arg reason "$reason" \
    '([
      {name: "Host", value: $host, inline: true},
      {name: "Destination", value: $destination, inline: true}
    ]
    + (if $status == "start" then [] else [{name: "Duration", value: $duration, inline: true}] end)
    + (if $status == "success" and $scanned != "n/a" then [{name: "Scanned", value: $scanned, inline: true}] else [] end)
    + (if $status == "success" and $added != "n/a" then [{name: "Added", value: $added, inline: true}] else [] end)
    + (if $status == "success" and $files != "" then [{name: "Files", value: $files, inline: false}] else [] end)
    + (if $status == "failure" and $reason != "" then [{name: "Reason", value: $reason, inline: false}] else [] end))')"

  payload="$(jq -n \
    --arg title "$title" \
    --argjson color "$color" \
    --argjson fields "$fields" \
    --arg footer "$(date '+%H:%M:%S %d/%m/%y')" \
    --arg timestamp "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{embeds: [{
      title: $title,
      color: $color,
      fields: $fields,
      footer: {text: $footer},
      timestamp: $timestamp
    }]}')"

  curl --fail --silent --show-error --max-time 10 \
    -H 'Content-Type: application/json' \
    -d "$payload" \
    "$(cat "$WEBHOOKFILE")" >/dev/null 2>&1 || true
}

is_pod_done() {
  local uid="$1"
  grep -Fq -- "$uid" "$WORKDIR/pod-done.tsv" 2>/dev/null
}

check_pod_failures() {
  local ns name uid json current_uid phase elapsed bad

  [ -f "$WORKDIR/pods.tsv" ] || return 0

  while IFS=$'\t' read -r ns name uid; do
    [ -n "$uid" ] || continue
    is_pod_done "$uid" && continue

    json="$(kubectl -n "$ns" get pod "$name" -o json 2>/dev/null || true)"
    elapsed=$(( $(date +%s) - SCALE_EPOCH ))

    if [ -z "$json" ]; then
      printf '%s\n' "$uid" >> "$WORKDIR/pod-done.tsv"
      if [ "$elapsed" -ge "$POD_TERMINATION_TIMEOUT" ]; then
        fail "pod $ns/$name took ${elapsed}s to terminate"
      fi
      continue
    fi

    current_uid="$(printf '%s' "$json" | jq -r '.metadata.uid // ""')"
    if [ "$current_uid" != "$uid" ]; then
      printf '%s\n' "$uid" >> "$WORKDIR/pod-done.tsv"
      if [ "$elapsed" -ge "$POD_TERMINATION_TIMEOUT" ]; then
        fail "pod $ns/$name took ${elapsed}s to terminate"
      fi
      continue
    fi

    phase="$(printf '%s' "$json" | jq -r '.status.phase // ""')"
    if [ "$phase" = 'Succeeded' ] || [ "$phase" = 'Completed' ]; then
      printf '%s\n' "$uid" >> "$WORKDIR/pod-done.tsv"
      if [ "$elapsed" -ge "$POD_TERMINATION_TIMEOUT" ]; then
        fail "pod $ns/$name took ${elapsed}s to terminate"
      fi
      continue
    fi

    bad="$(printf '%s' "$json" | jq -r '
      [
        .status.containerStatuses[]?,
        .status.initContainerStatuses[]?
      ]
      | map(select(
          (.state.terminated.exitCode // -1) == 137
          or (.state.terminated.reason // "") == "OOMKilled"
          or (.lastState.terminated.exitCode // -1) == 137
          or (.lastState.terminated.reason // "") == "OOMKilled"
        ))
      | length
    ')"
    if [ "$bad" != '0' ]; then
      fail "force-kill detected while terminating: $ns/$name"
    fi

    if [ "$elapsed" -ge "$POD_TERMINATION_TIMEOUT" ]; then
      fail "pod $ns/$name took ${elapsed}s to terminate"
    fi
  done < "$WORKDIR/pods.tsv"
}

pods_gone() {
  local ns name uid json current_uid phase remaining=0

  [ -f "$WORKDIR/pods.tsv" ] || return 0

  while IFS=$'\t' read -r ns name uid; do
    [ -n "$uid" ] || continue
    is_pod_done "$uid" && continue

    json="$(kubectl -n "$ns" get pod "$name" --ignore-not-found=true -o json 2>/dev/null)" || fail "failed to query pod $ns/$name"
    [ -z "$json" ] && continue

    current_uid="$(printf '%s' "$json" | jq -r '.metadata.uid // ""')"
    [ "$current_uid" != "$uid" ] && continue

    phase="$(printf '%s' "$json" | jq -r '.status.phase // ""')"
    if [ "$phase" = 'Succeeded' ] || [ "$phase" = 'Completed' ]; then
      continue
    fi

    remaining=$((remaining + 1))
  done < "$WORKDIR/pods.tsv"

  [ "$remaining" -eq 0 ]
}

longhorn_detached() {
  local volumes_json va_json not_ready

  volumes_json="$(kubectl -n longhorn-system get volumes.longhorn.io -o json)" || fail 'failed to query Longhorn volumes'
  va_json="$(kubectl -n longhorn-system get volumeattachments.longhorn.io -o json)" || fail 'failed to query Longhorn volumeattachments'

  not_ready="$(printf '%s\n%s' "$volumes_json" "$va_json" | jq -r --slurp '
    .[0].items[] as $v
    | .[1].items[] as $va
    | select($va.spec.volume == $v.metadata.name)
    | select(
        ($v.status.state // "") != "detached"
        or (($v.spec.nodeID // "") != "")
        or (($v.status.currentNodeID // "") != "")
        or (($v.status.currentMigrationNodeID // "") != "")
        or (($v.status.restoreRequired // false) == true)
        or ($va.spec.attachmentTickets // {} | length > 0)
      )
    | $v.metadata.name
  ')"

  [ -z "$not_ready" ]
}

restore_workloads() {
  local kind ns name replicas

  [ -f "$WORKDIR/scale.tsv" ] || return 0

  local restore_deadline=$((SECONDS + RESTORE_TIMEOUT))

  while IFS=$'\t' read -r kind ns name replicas; do
    [ -n "$kind" ] || continue
    if ! kubectl -n "$ns" scale "$kind/$name" --replicas="$replicas" --timeout=90s >/dev/null 2>&1; then
      CLEANUP_RC=1
      CLEANUP_REASON="${CLEANUP_REASON}failed to scale $kind/$ns/$name; "
    fi
  done < "$WORKDIR/scale.tsv"

  while IFS=$'\t' read -r kind ns name replicas; do
    [ -n "$kind" ] || continue
    [ "$replicas" -gt 0 ] || continue

    until [ "$(kubectl -n "$ns" get "$kind/$name" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || printf '0')" = "$replicas" ]; do
      if [ "$SECONDS" -ge "$restore_deadline" ]; then
        CLEANUP_RC=1
        CLEANUP_REASON="${CLEANUP_REASON}timeout waiting for $kind/$ns/$name to be ready; "
        break
      fi
      sleep 5
    done
  done < "$WORKDIR/scale.tsv"
}

restore_flux() {
  local group ns name

  [ -f "$WORKDIR/restore.txt" ] || return 0

  while IFS=$'\t' read -r group ns name; do
    [ -n "$group" ] || continue
    if ! kubectl -n "$ns" patch "$group" "$name" --type=merge -p '{"spec":{"suspend":false}}' >/dev/null 2>&1; then
      CLEANUP_RC=1
    fi
  done < "$WORKDIR/restore.txt"
}

cleanup_stale_snapshot_tickets() {
  local va id snap

  : > "$WORKDIR/failed-snapshots.txt"
  kubectl -n longhorn-system get snapshots.longhorn.io -o json \
    | jq -r --arg window "$WINDOW_START" '
      .items[]
      | select(.metadata.creationTimestamp >= $window)
      | select((.status.error // "") | contains("failed to take snapshot"))
      | .metadata.name
    ' >> "$WORKDIR/failed-snapshots.txt"

  while IFS= read -r snap; do
    [ -n "$snap" ] || continue
    kubectl -n longhorn-system delete snapshots.longhorn.io "$snap" --wait=false \
      || CLEANUP_RC=1
  done < "$WORKDIR/failed-snapshots.txt"

  : > "$WORKDIR/all-snapshot-tickets.tsv"
  : > "$WORKDIR/stale-tickets.tsv"
  kubectl -n longhorn-system get volumeattachments.longhorn.io -o json \
    | jq -r '
      .items[]
      | .metadata.name as $va
      | (.spec.attachmentTickets // {})
      | to_entries[]
      | select(.key | startswith("snapshot-controller-backup-") or startswith("backup-controller-backup-"))
      | [$va, .key] | @tsv
    ' > "$WORKDIR/all-snapshot-tickets.tsv"

  if [ -s "$WORKDIR/failed-snapshots.txt" ]; then
    grep -F -f "$WORKDIR/failed-snapshots.txt" "$WORKDIR/all-snapshot-tickets.tsv" \
      > "$WORKDIR/stale-tickets.tsv"
  fi

  while IFS=$'\t' read -r va id; do
    [ -n "$va" ] || continue
    kubectl -n longhorn-system patch "$va" --type=json \
      -p="[{\"op\":\"remove\",\"path\":\"/spec/attachmentTickets/$id\"}]" \
      || CLEANUP_RC=1
  done < "$WORKDIR/stale-tickets.tsv"
}

write_status_running() {
  local tmp="${STATUS_FILE}.$$"

  if jq -n \
    --arg run_id "$RUN_ID" \
    --arg window_start "$WINDOW_START" \
    '{run_id: $run_id, status: "running", reason: "", window_start: $window_start, finished_at: ""}' > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$STATUS_FILE"
  else
    rm -f "$tmp"
  fi
}

write_status_file() {
  local rc="$1" reason="$2"
  local status='failure' finished duration tmp

  [ "$rc" -eq 0 ] && status='success'
  finished="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  duration="$(( $(date +%s) - WINDOW_EPOCH ))"
  tmp="${STATUS_FILE}.$$"

  if jq -n \
    --arg run_id "$RUN_ID" \
    --arg status "$status" \
    --arg reason "$reason" \
    --arg window_start "$WINDOW_START" \
    --arg finished_at "$finished" \
    --argjson duration_seconds "$duration" \
    --arg scanned_bytes "$BACKUP_SIZE_BYTES" \
    --arg added_bytes "$BACKUP_ADDED_BYTES" \
    --arg files_summary "$BACKUP_FILES_SUMMARY" \
    --arg destination "$DESTINATION" \
    '{
      run_id: $run_id,
      status: $status,
      reason: $reason,
      window_start: $window_start,
      finished_at: $finished_at,
      duration_seconds: $duration_seconds,
      scanned_bytes: $scanned_bytes,
      added_bytes: $added_bytes,
      files_summary: $files_summary,
      destination: $destination
    }' > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$STATUS_FILE"
  else
    rm -f "$tmp"
  fi
}

cleanup() {
  local rc="$?"
  local reason

  trap - EXIT INT TERM
  set +e

  cleanup_stale_snapshot_tickets
  restore_workloads
  restore_flux

  kubectl -n longhorn-system delete job "$BACKUP_JOB" --ignore-not-found=true --wait=false >/dev/null 2>&1 || true

  if [ "$rc" -eq 0 ] && [ "$CLEANUP_RC" -ne 0 ]; then
    rc=1
  fi

  if [ "$rc" -eq 0 ]; then
    notify 'success' 'backup completed'
  else
    reason="$(cat "$WORKDIR/reason" 2>/dev/null || printf 'exit %s' "$rc")"
    [ -n "$CLEANUP_REASON" ] && reason="${reason}; ${CLEANUP_REASON}"
    notify 'failure' "$reason"
  fi

  write_status_file "$rc" "${reason:-}"

  rm -rf "$WORKDIR"
  exit "$rc"
}

trap cleanup EXIT
trap 'fail "received termination signal"' INT TERM

verify_detach_coverage() {
  local unhandled

  kubectl -n longhorn-system get volumes.longhorn.io -o json > "$WORKDIR/volumes.json"
  kubectl get pv -o json > "$WORKDIR/pv.json"

  for ns in "${NAMESPACES[@]}"; do
    kubectl -n "$ns" get deployments,statefulsets -o json > "$WORKDIR/scaled-$ns.json"
  done

  jq -r -s '
    map(
      .items[]
      | . as $workload
      | $workload.spec.template.spec.volumes[]?
      | .persistentVolumeClaim.claimName? // empty
      | $workload.metadata.namespace + "/" + .
    )
    | unique[]
  ' "$WORKDIR"/scaled-*.json > "$WORKDIR/scaled-pvcs.txt"

  jq -r --slurpfile volumes "$WORKDIR/volumes.json" '
    .items[]
    | . as $pv
    | select(any($volumes[0].items[]; .metadata.name == $pv.metadata.name))
    | $pv.spec.claimRef
    | select(. != null)
    | .namespace + "/" + .name
  ' "$WORKDIR/pv.json" | LC_ALL=C sort -u > "$WORKDIR/longhorn-pvcs.txt"

  unhandled="$(LC_ALL=C comm -23 "$WORKDIR/longhorn-pvcs.txt" "$WORKDIR/scaled-pvcs.txt")"
  [ -z "$unhandled" ] || fail "unhandled Longhorn PVCs: $(printf '%s' "$unhandled" | tr '\n' ' ')"
}

suspend_resources() {
  local group file ns name suspended

  : > "$WORKDIR/restore.txt"

  for entry in \
    'kustomizations.kustomize.toolkit.fluxcd.io:flux-kustomizations.tsv' \
    'helmreleases.helm.toolkit.fluxcd.io:flux-helmreleases.tsv'; do
    group="${entry%%:*}"
    file="${entry#*:}"
    kubectl get "$group" -A -o json \
      | jq -r --arg group "$group" '
        .items[]
        | [
            $group,
            .metadata.namespace,
            .metadata.name,
            ((.spec.suspend // false) | tostring)
          ]
        | @tsv
      ' > "$WORKDIR/$file"

    while IFS=$'\t' read -r group ns name suspended; do
      [ -n "$group" ] || continue
      if [ "$suspended" != 'true' ]; then
        kubectl -n "$ns" patch "$group" "$name" --type=merge -p '{"spec":{"suspend":true}}' >/dev/null
        printf '%s\t%s\t%s\n' "$group" "$ns" "$name" >> "$WORKDIR/restore.txt"
      fi
    done < "$WORKDIR/$file"
  done

  kubectl get cronjobs.batch -A -o json \
    | jq -r '
      .items[]
      | [
          "cronjobs.batch",
          .metadata.namespace,
          .metadata.name,
          ((.spec.suspend // false) | tostring)
        ]
      | @tsv
    ' > "$WORKDIR/cronjobs.tsv"

  while IFS=$'\t' read -r group ns name suspended; do
    [ -n "$group" ] || continue
    if [ "$suspended" != 'true' ]; then
      kubectl -n "$ns" patch "$group" "$name" --type=merge -p '{"spec":{"suspend":true}}' >/dev/null
      printf '%s\t%s\t%s\n' "$group" "$ns" "$name" >> "$WORKDIR/restore.txt"
    fi
  done < "$WORKDIR/cronjobs.tsv"
}

record_and_scale() {
  local kind ns name replicas

  : > "$WORKDIR/scale.tsv"

  for ns in "${NAMESPACES[@]}"; do
    kubectl -n "$ns" get deployments,statefulsets -o json \
      | jq -r --arg ns "$ns" '
        .items[]
        | [
            (.kind | ascii_downcase),
            $ns,
            .metadata.name,
            ((.spec.replicas // (if .kind == "Deployment" then 1 else 0 end)) | tostring)
          ]
        | @tsv
      ' >> "$WORKDIR/scale.tsv"
  done

  kubectl get pods -A -o json \
    | jq -r --argjson namespaces "$(printf '%s\n' "${NAMESPACES[@]}" | jq -R . | jq -s .)" '
      .items[]
      | . as $pod
      | select($namespaces | index($pod.metadata.namespace))
      | select(($pod.status.phase // "") != "Succeeded")
      | select(($pod.status.phase // "") != "Completed")
      | select(any($pod.metadata.ownerReferences[]?; .kind == "ReplicaSet" or .kind == "StatefulSet"))
      | [$pod.metadata.namespace, $pod.metadata.name, $pod.metadata.uid]
      | @tsv
    ' > "$WORKDIR/pods-raw.tsv"

  : > "$WORKDIR/pods.tsv"
  : > "$WORKDIR/pod-done.tsv"
  SCALE_EPOCH="$(date +%s)"
  DETACH_DEADLINE=$((SCALE_EPOCH + DETACH_TIMEOUT))

  while IFS=$'\t' read -r ns name uid; do
    printf '%s\t%s\t%s\n' "$ns" "$name" "$uid" >> "$WORKDIR/pods.tsv"
  done < "$WORKDIR/pods-raw.tsv"
  rm -f "$WORKDIR/pods-raw.tsv"

  while IFS=$'\t' read -r kind ns name replicas; do
    kubectl -n "$ns" scale "$kind/$name" --replicas=0 --timeout=90s >/dev/null
  done < "$WORKDIR/scale.tsv"
}

wait_for_detach() {
  until pods_gone && longhorn_detached; do
    check_pod_failures
    if [ "$(date +%s)" -ge "$DETACH_DEADLINE" ]; then
      fail 'workloads or Longhorn volumes not detached within timeout'
    fi
    sleep 5
  done
  check_pod_failures
}

check_timeout() {
  if [ "$(date -u +%s)" -ge "$TOTAL_DEADLINE" ]; then
    fail 'backup timed out'
  fi
}

start_longhorn_backup() {
  kubectl -n longhorn-system create job "$BACKUP_JOB" --from=cronjob/backup
  kubectl -n longhorn-system label job "$BACKUP_JOB" "fern-backup-run=$RUN_ID" --overwrite
  kubectl -n longhorn-system annotate job "$BACKUP_JOB" "fern-backup-window=$WINDOW_START" --overwrite
}

fresh_job_succeeded() {
  kubectl -n longhorn-system get job "$BACKUP_JOB" -o json \
    | jq -e '((.status.succeeded // 0) >= 1)' >/dev/null
}

fresh_job_failed() {
  kubectl -n longhorn-system get job "$BACKUP_JOB" -o json \
    | jq -e 'any(.status.conditions[]?; .type == "Failed" and .status == "True")' >/dev/null
}

fresh_backup_error() {
  kubectl -n longhorn-system get backups.longhorn.io -o json \
    | jq -e --arg window "$WINDOW_START" '
      any(
        .items[];
        .metadata.creationTimestamp >= $window and ((.status.state // "") == "Error")
      )
    ' >/dev/null
}

backupvolumes_ok() {
  local missing

  kubectl -n longhorn-system get backupvolumes.longhorn.io -o json > "$WORKDIR/backupvolumes.json" || fail 'failed to query backupvolumes'

  missing="$(jq -r --slurpfile volumes "$WORKDIR/volumes.json" --arg window "$WINDOW_START" '
    ($volumes[0].items | map(.metadata.name)) as $existing
    | ($existing - [ .items[] | .metadata.labels["backup-volume"] // empty ])
      + [ .items[]
          | .metadata.labels["backup-volume"] as $vol
          | select(($existing | index($vol)) != null)
          | select((.status.lastBackupAt // "") < $window)
          | $vol
        ]
    | unique[]
  ' "$WORKDIR/backupvolumes.json")"

  [ -z "$missing" ]
}

wait_for_backup() {
  local started_at

  start_longhorn_backup
  started_at="$(date +%s)"

  until fresh_job_succeeded && backupvolumes_ok; do
    check_timeout
    if fresh_job_failed; then
      fail 'fresh Longhorn backup job failed'
    fi
    if fresh_backup_error; then
      fail 'fresh Longhorn backup CR is in Error'
    fi
    if [ $(( $(date +%s) - started_at )) -ge "$LONGHORN_BACKUP_TIMEOUT" ]; then
      fail 'fresh Longhorn backup did not complete within timeout'
    fi
    sleep 10
  done

  if fresh_job_failed; then
    fail 'fresh Longhorn backup job failed'
  fi
  if fresh_backup_error; then
    fail 'fresh Longhorn backup CR is in Error'
  fi
}

[ -r "$PASSFILE" ] || fail 'restic password file is not readable'
[ -r "$KEYFILE" ] || fail 'storagebox SSH key file is not readable'
[ -r "$WEBHOOKFILE" ] || fail 'discord webhook file is not readable'

notify 'start' 'backup window started'
write_status_running

restic -r "$REPO" --password-file "$PASSFILE" "${SFTP_OPTS[@]}" snapshots >/dev/null \
  || fail 'restic repository is not reachable'

verify_detach_coverage
suspend_resources
record_and_scale
wait_for_detach
wait_for_backup

restic -r "$REPO" --password-file "$PASSFILE" "${SFTP_OPTS[@]}" backup \
  --json --quiet \
  --tag fern-daily \
  --tag "$(date -u +%Y%m%dT%H%M%SZ)" \
  /mnt/storage/backupstore \
  /mnt/storage/data \
  --exclude=/mnt/storage/data/downloads \
  --exclude=/mnt/storage/data/anime \
  --exclude=/mnt/storage/data/movies \
  --exclude=/mnt/storage/data/series \
  --exclude=/mnt/storage/data/shows \
  > "$WORKDIR/restic-backup.jsonl"

summary="$(jq -c -r 'select(.message_type == "summary")' "$WORKDIR/restic-backup.jsonl" 2>/dev/null | tail -n 1 || true)"
if [ -n "$summary" ]; then
  BACKUP_SIZE_BYTES="$(printf '%s' "$summary" | jq -r '.total_bytes_processed // empty' 2>/dev/null || true)"
  BACKUP_DURATION_SECONDS="$(printf '%s' "$summary" | jq -r '.total_duration // empty' 2>/dev/null || true)"
  BACKUP_ADDED_BYTES="$(printf '%s' "$summary" | jq -r '.data_added // empty' 2>/dev/null || true)"
  files_new="$(printf '%s' "$summary" | jq -r '.files_new // empty' 2>/dev/null || true)"
  files_changed="$(printf '%s' "$summary" | jq -r '.files_changed // empty' 2>/dev/null || true)"
  files_unmodified="$(printf '%s' "$summary" | jq -r '.files_unmodified // empty' 2>/dev/null || true)"
  if [ -n "$files_new" ] && [ -n "$files_changed" ] && [ -n "$files_unmodified" ]; then
    BACKUP_FILES_SUMMARY="$(printf '+%s new · ~%s changed · %s unmodified' "$files_new" "$files_changed" "$files_unmodified")"
  fi
fi
