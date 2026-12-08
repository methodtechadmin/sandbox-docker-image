#!/bin/sh
set -e

# Timestamped logs for debugging unexpected container / ECS stops
sandbox_log() {
  echo "[sandbox $(date -u +"%Y-%m-%dT%H:%M:%SZ")] $*"
}

# One-shot resource snapshot (OOM, disk full, ECS stop, etc.)
sandbox_diag_snapshot() {
  _label="${1:-snapshot}"
  sandbox_log "diag ($_label) loadavg=$(cat /proc/loadavg 2>/dev/null || echo n/a)"
  if command -v free >/dev/null 2>&1; then
    sandbox_log "diag ($_label) memory: $(free -m 2>/dev/null | tr '\n' ' ' | sed 's/  */ /g')"
  else
    sandbox_log "diag ($_label) meminfo: $(grep -E '^(MemTotal|MemAvailable|MemFree):' /proc/meminfo 2>/dev/null | tr '\n' ' ')"
  fi
  sandbox_log "diag ($_label) disk: $(df -h / /tmp "$WORKSPACE" 2>/dev/null | tr '\n' ';')"
  # cgroup v2 (common on Fargate / modern ECS)
  if [ -r /sys/fs/cgroup/memory.max ]; then
    sandbox_log "diag ($_label) cgroup2 memory.max=$(cat /sys/fs/cgroup/memory.max 2>/dev/null) memory.current=$(cat /sys/fs/cgroup/memory.current 2>/dev/null)"
    if [ -r /sys/fs/cgroup/memory.events ]; then
      sandbox_log "diag ($_label) cgroup2 memory.events: $(tr '\n' ' ' </sys/fs/cgroup/memory.events 2>/dev/null)"
    fi
  fi
  # cgroup v1 fallback
  if [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
    sandbox_log "diag ($_label) cgroup1 limit=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null) usage=$(cat /sys/fs/cgroup/memory/memory.usage_in_bytes 2>/dev/null)"
  fi
  if command -v ps >/dev/null 2>&1; then
    sandbox_log "diag ($_label) top rss (first 6): $(ps -eo pid,rss,args --sort=-rss 2>/dev/null | head -6 | tr '\n' ' | ')"
  fi
}

# Periodic heartbeat while sandbox runs (interval sec, default 300; set SANDBOX_DIAG_INTERVAL_SEC=0 to disable)
sandbox_diag_loop() {
  _uvicorn_pid="$1"
  _code_pid="$2"
  _interval="${SANDBOX_DIAG_INTERVAL_SEC:-300}"
  case "$_interval" in ''|*[!0-9]*) _interval=300 ;; esac
  [ "$_interval" -eq 0 ] && return
  _n=0
  while true; do
    sleep "$_interval" || break
    _n=$((_n + 1))
    sandbox_log "heartbeat #$_n (every ${_interval}s) - checking children"
    if [ -n "$_uvicorn_pid" ] && kill -0 "$_uvicorn_pid" 2>/dev/null; then
      sandbox_log "heartbeat uvicorn pid=$_uvicorn_pid OK"
    else
      sandbox_log "heartbeat WARNING uvicorn pid=$_uvicorn_pid not running (archive API down?)"
    fi
    if [ -n "$_code_pid" ] && kill -0 "$_code_pid" 2>/dev/null; then
      sandbox_log "heartbeat code-server pid=$_code_pid OK"
    else
      sandbox_log "heartbeat WARNING code-server pid=$_code_pid not running"
    fi
    sandbox_diag_snapshot "heartbeat-$_n"
    if [ -n "${ECS_CONTAINER_METADATA_URI_V4:-}" ] && command -v curl >/dev/null 2>&1; then
      _t=$(curl -sS --max-time 2 "${ECS_CONTAINER_METADATA_URI_V4}/task" 2>/dev/null) || _t=""
      [ -n "$_t" ] && sandbox_log "heartbeat ECS task (truncated): $(echo "$_t" | head -c 1500)"
    fi
  done
}

sandbox_log "Starting sandbox"

# Load custom Python environment configuration if present
if [ -f "/app/setup.sh" ]; then
  # shellcheck source=/dev/null
  . "/app/setup.sh"
fi

############################################
# WAIT FOR EFS / PYTHON_CMD TO BE AVAILABLE
############################################

_efs_wait=0
_efs_max_wait=60
while [ ! -x "$PYTHON_CMD" ]; do
  if [ "$_efs_wait" -ge "$_efs_max_wait" ]; then
    sandbox_log "ERROR: PYTHON_CMD ($PYTHON_CMD) not found after ${_efs_max_wait}s. EFS may not be mounted."
    exit 1
  fi
  sleep 2
  _efs_wait=$((_efs_wait + 2))
done

WORKSPACE="/workspace"
ARCHIVE_TRIGGER_SOURCE="process-exit"
AUTO_STOP_SECONDS="${AUTO_STOP_SECONDS:-21600}"

S3_BUCKET=${S3_BUCKET}
USER_ID=${USER_ID}
SESSION_ID=${SESSION_ID}
# An empty BRANCH would skip the S3 restore and clone a fresh repo over the user's work.
BRANCH=${BRANCH:-scratch}

############################################
# IMMUTABLE SANDBOX IDENTITY
############################################
# Root-owned and read-only, so code running as coder (the mtech library, user code)
# can read the username but not change it. Not in /workspace: coder owns that folder.
SANDBOX_IDENTITY_DIR=/etc/sandbox
mkdir -p "$SANDBOX_IDENTITY_DIR"
rm -f "$SANDBOX_IDENTITY_DIR/username" "$SANDBOX_IDENTITY_DIR/session_id"
printf '%s' "${SANDBOX_USERNAME:-}" > "$SANDBOX_IDENTITY_DIR/username"
printf '%s' "${SESSION_ID:-}" > "$SANDBOX_IDENTITY_DIR/session_id"
chown -R root:root "$SANDBOX_IDENTITY_DIR"
chmod 755 "$SANDBOX_IDENTITY_DIR"
chmod 444 "$SANDBOX_IDENTITY_DIR/username" "$SANDBOX_IDENTITY_DIR/session_id"
if [ -n "${SANDBOX_USERNAME:-}" ]; then
  sandbox_log "Sandbox identity written: user=$SANDBOX_USERNAME"
else
  sandbox_log "WARNING: SANDBOX_USERNAME missing; $SANDBOX_IDENTITY_DIR/username is empty"
fi

############################################
# ARCHIVE FUNCTION (UPLOAD WORKSPACE)
############################################

# Build a tarball in a private temp file, check it reads back completely, then upload.
# Usage: upload_verified_tarball <s3-dest> <tar args...>
upload_verified_tarball() {
  _dest="$1"
  shift
  _tmp=$(mktemp /tmp/sandbox-archive-XXXXXX) || return 1
  _rc=0
  if ! tar czf "$_tmp" "$@"; then
    _rc=1
  elif ! tar tzf "$_tmp" >/dev/null; then
    sandbox_log "Tarball failed verification, not uploading: $_dest"
    _rc=1
  elif ! aws s3 cp "$_tmp" "$_dest" --only-show-errors; then
    _rc=1
  fi
  rm -f "$_tmp"
  return "$_rc"
}

archive_editor_state() {
  if [ -z "$S3_BUCKET" ] || [ -z "$USER_ID" ]; then
    sandbox_log "Missing S3_BUCKET or USER_ID. Skipping editor archive."
    return 1
  fi

  _failed=0
  _ext_dir="/home/coder/.local/share/code-server/extensions"
  _ext_names=""
  if [ -d "$_ext_dir" ]; then
    for _d in "$_ext_dir"/*; do
      [ -d "$_d" ] || continue
      _base=$(basename "$_d")
      case "$_base" in
        GitHub.copilot*|github.copilot*) continue ;;
      esac
      _ext_names="${_ext_names} ${_base}"
    done
  fi
  _ext_names=$(echo "$_ext_names" | sed 's/^ *//')
  sandbox_log "Extension folders to archive: ${_ext_names:-<none>}"

  if [ -n "$_ext_names" ]; then
    if upload_verified_tarball "s3://$S3_BUCKET/$USER_ID/vscode-extensions.tar.gz" \
        --exclude='GitHub.copilot*' \
        --exclude='github.copilot*' \
        -C "$_ext_dir" .; then
      sandbox_log "Extensions uploaded: s3://$S3_BUCKET/$USER_ID/vscode-extensions.tar.gz (${_ext_names})"
    else
      sandbox_log "Extensions upload failed"
      _failed=1
    fi
  else
    sandbox_log "No extension folders on disk; leaving existing S3 extensions archive unchanged"
    _failed=1
  fi

  _share="/home/coder/.local/share"
  if [ -d "$_share/code-server" ]; then
    if upload_verified_tarball "s3://$S3_BUCKET/$USER_ID/vscode-user-data.tar.gz" \
        --exclude='code-server/extensions' \
        --exclude='code-server/extensions/*' \
        -C "$_share" code-server; then
      sandbox_log "User data uploaded: s3://$S3_BUCKET/$USER_ID/vscode-user-data.tar.gz"
    else
      sandbox_log "User data upload failed"
      _failed=1
    fi
  else
    sandbox_log "code-server user data directory missing"
    _failed=1
  fi

  return "$_failed"
}

# Same lock file as internal_api.py, so a direct upload never overlaps an API archive job.
ARCHIVE_FLOCK_PATH="/run/sandbox-archive.flock"
# Written only after the workspace was restored from S3 (or S3 was confirmed empty).
# Without it, saves must not use --delete: the workspace may not hold the user's files.
RESTORE_OK_MARKER="/run/sandbox-restore.ok"
# This container's ECS task ARN, shared with internal_api.py.
TASK_ARN_FILE="/run/sandbox-task-arn"
SANDBOX_TASK_ARN=""

# False only when s3://<bucket>/<user>/.active-task names a different (newer) container.
# Unknown states (no ARN, S3 read error, no marker yet) count as current.
sandbox_is_current_task() {
  [ -n "$SANDBOX_TASK_ARN" ] || return 0
  if [ -z "$S3_BUCKET" ] || [ -z "$USER_ID" ]; then
    return 0
  fi
  _active_task=$(aws s3 cp "s3://$S3_BUCKET/$USER_ID/.active-task" - 2>/dev/null) || return 0
  if [ -z "$_active_task" ] || [ "$_active_task" = "$SANDBOX_TASK_ARN" ]; then
    return 0
  fi
  sandbox_log "Superseded by newer container ($_active_task); this container ($SANDBOX_TASK_ARN) must not save"
  return 1
}

archive_workspace() {
  _lock_wait="${ARCHIVE_FLOCK_WAIT_SEC:-600}"
  case "$_lock_wait" in ''|*[!0-9]*) _lock_wait=600 ;; esac
  if command -v flock >/dev/null 2>&1 && ( : >>"$ARCHIVE_FLOCK_PATH" ) 2>/dev/null; then
    exec 9>>"$ARCHIVE_FLOCK_PATH"
    if ! flock -w "$_lock_wait" 9; then
      sandbox_log "Another archive is still running after ${_lock_wait}s; skipping direct upload"
      exec 9>&-
      return 1
    fi
    _archive_workspace_unlocked
    _rc_ws=$?
    exec 9>&-
    return "$_rc_ws"
  fi
  sandbox_log "Archive lock unavailable; uploading without it"
  _archive_workspace_unlocked
}

_archive_workspace_unlocked() {
  if ! sandbox_is_current_task; then
    sandbox_log "Skipping save: a newer container owns this workspace"
    return 0
  fi
  sandbox_log "Archiving extensions, editor state, and workspace (trigger=$ARCHIVE_TRIGGER_SOURCE)..."

  _failed=0
  # Extensions before the workspace sync. A kill during the file sync must
  # not drop an extension that was installed in this session.
  if ! archive_editor_state; then
    sandbox_log "Editor archive failed"
    _failed=1
  fi

  if [ -z "$S3_BUCKET" ] || [ -z "$USER_ID" ] || [ -z "$BRANCH" ]; then
    sandbox_log "Missing env vars. Skipping workspace sync."
    return 1
  fi

  S3_PREFIX="$USER_ID/$BRANCH"

  if [ -f "$RESTORE_OK_MARKER" ]; then
    _sync_delete="--delete"
  else
    _sync_delete=""
    sandbox_log "WARNING: workspace restore not confirmed; uploading without --delete"
  fi

  if aws s3 sync "$WORKSPACE/" "s3://$S3_BUCKET/$S3_PREFIX/" \
    $_sync_delete \
    --exclude "__pycache__/*" \
    --exclude ".git/*" \
    --exclude ".pytest_cache/*" \
    --exclude ".venv/*" \
    --exclude "venv/*" \
    --only-show-errors; then
    sandbox_log "Workspace archive complete: s3://$S3_BUCKET/$S3_PREFIX/"
  else
    sandbox_log "Workspace archive failed: s3://$S3_BUCKET/$S3_PREFIX/"
    _failed=1
  fi

  return "$_failed"
}

############################################
# PERIODIC WORKSPACE SYNC (FILES ONLY)
############################################
#
# Every PERIODIC_SYNC_SECONDS (default 300, 0 disables) copy the workspace to a
# private snapshot and upload that snapshot, so S3 mirrors one moment of the
# workspace even while the user keeps editing. Extensions are not included.

PERIODIC_SYNC_SECONDS="${PERIODIC_SYNC_SECONDS:-300}"
SYNC_SNAPSHOT_DIR="/tmp/sandbox-sync-snapshot"
SYNC_LOOP_PID_FILE="/run/sandbox-sync-loop.pid"
SYNC_CHILD_PID_FILE="/run/sandbox-sync-child.pid"
SYNC_STOP_FLAG="/run/sandbox-sync.stop"
# Free space that must remain on /tmp after the snapshot, so the user's own writes never hit a full disk.
SYNC_MIN_FREE_KB=524288
# Extra rsync passes when files change during the copy; after that the latest copy is uploaded anyway.
SYNC_MAX_RECHECK_PASSES=3
SYNC_LOW_PRIO="nice -n 10"
if command -v ionice >/dev/null 2>&1 && ionice -c2 -n7 true 2>/dev/null; then
  SYNC_LOW_PRIO="$SYNC_LOW_PRIO ionice -c2 -n7"
fi

# Must match the aws s3 sync excludes in _archive_workspace_unlocked. Those aws patterns
# only match at the workspace root, hence the anchored rsync patterns.
SYNC_RSYNC_EXCLUDES="--exclude=/__pycache__/ --exclude=/.git/ --exclude=/.pytest_cache/ --exclude=/.venv/ --exclude=/venv/"

# Run one step in the background and record its pid, so stop_periodic_sync can
# kill a copy or upload that is in progress instead of waiting for it.
# setsid gives the step its own process group: helpers it forks also hold the
# archive lock (fd 9), and all of them must die for the final save to proceed.
_sync_run() {
  if command -v setsid >/dev/null 2>&1; then
    setsid "$@" &
  else
    "$@" &
  fi
  _sync_child=$!
  echo "$_sync_child" > "$SYNC_CHILD_PID_FILE"
  wait "$_sync_child"
  _sync_child_rc=$?
  rm -f "$SYNC_CHILD_PID_FILE"
  return "$_sync_child_rc"
}

_sync_has_disk_space() {
  _ws_kb=$($SYNC_LOW_PRIO du -sk "$WORKSPACE" 2>/dev/null | awk '{print $1}')
  _free_kb=$(df -Pk /tmp 2>/dev/null | awk 'NR==2 {print $4}')
  case "$_ws_kb" in ''|*[!0-9]*) return 1 ;; esac
  case "$_free_kb" in ''|*[!0-9]*) return 1 ;; esac
  if [ $((_ws_kb + SYNC_MIN_FREE_KB)) -gt "$_free_kb" ]; then
    sandbox_log "Periodic sync skipped: workspace ${_ws_kb}KB, only ${_free_kb}KB free on /tmp"
    return 1
  fi
  return 0
}

# rsync exit 24 means a file vanished mid-copy (user deleted it); the snapshot is still valid.
_sync_rsync_pass() {
  # shellcheck disable=SC2086
  _sync_run $SYNC_LOW_PRIO rsync -a --delete --itemize-changes $SYNC_RSYNC_EXCLUDES \
    "$WORKSPACE/" "$SYNC_SNAPSHOT_DIR/" > "$1"
  case $? in
    0|24) return 0 ;;
    *) return 1 ;;
  esac
}

_sync_snapshot_workspace() {
  _changes_file=$(mktemp /tmp/sandbox-sync-changes-XXXXXX) || return 1
  if ! _sync_rsync_pass "$_changes_file"; then
    rm -f "$_changes_file"
    return 1
  fi
  _pass=1
  while [ "$_pass" -le "$SYNC_MAX_RECHECK_PASSES" ]; do
    [ -f "$SYNC_STOP_FLAG" ] && break
    if ! _sync_rsync_pass "$_changes_file"; then
      rm -f "$_changes_file"
      return 1
    fi
    _changed=$(wc -l < "$_changes_file" | tr -d ' ')
    if [ "$_changed" = "0" ]; then
      rm -f "$_changes_file"
      return 0
    fi
    sandbox_log "Periodic sync: $_changed entries changed during copy (recheck $_pass/$SYNC_MAX_RECHECK_PASSES)"
    _pass=$((_pass + 1))
  done
  rm -f "$_changes_file"
  sandbox_log "Periodic sync: workspace still changing; uploading the latest copy"
  return 0
}

_sync_upload_snapshot() {
  _sync_run $SYNC_LOW_PRIO aws s3 sync "$SYNC_SNAPSHOT_DIR/" "s3://$S3_BUCKET/$USER_ID/$BRANCH/" \
    --delete \
    --exclude "__pycache__/*" \
    --exclude ".git/*" \
    --exclude ".pytest_cache/*" \
    --exclude ".venv/*" \
    --exclude "venv/*" \
    --only-show-errors
}

sandbox_periodic_sync_once() {
  # Without a confirmed restore the workspace may not hold the user's files, and --delete would wipe S3.
  if [ ! -f "$RESTORE_OK_MARKER" ]; then
    sandbox_log "Periodic sync skipped: workspace restore not confirmed"
    return 0
  fi
  if ! sandbox_is_current_task; then
    sandbox_log "Periodic sync skipped: a newer container owns this workspace"
    return 0
  fi
  _sync_has_disk_space || return 0
  if ! ( : >>"$ARCHIVE_FLOCK_PATH" ) 2>/dev/null; then
    sandbox_log "Periodic sync skipped: archive lock file unavailable"
    return 0
  fi

  # Same lock as the stop-time save and internal_api.py; the copy and upload
  # inherit fd 9, so the lock stays held until they exit.
  exec 9>>"$ARCHIVE_FLOCK_PATH"
  if ! flock -n 9; then
    exec 9>&-
    sandbox_log "Periodic sync skipped: another save is running"
    return 0
  fi
  if [ -f "$SYNC_STOP_FLAG" ]; then
    exec 9>&-
    return 0
  fi

  _sync_started=$(date +%s)
  rm -rf "$SYNC_SNAPSHOT_DIR"
  if ! mkdir -m 700 "$SYNC_SNAPSHOT_DIR"; then
    exec 9>&-
    sandbox_log "Periodic sync failed: cannot create $SYNC_SNAPSHOT_DIR"
    return 0
  fi

  if _sync_snapshot_workspace && [ ! -f "$SYNC_STOP_FLAG" ] && _sync_upload_snapshot; then
    _sync_files=$(find "$SYNC_SNAPSHOT_DIR" -type f | wc -l | tr -d ' ')
    sandbox_log "Periodic sync complete: $_sync_files files to s3://$S3_BUCKET/$USER_ID/$BRANCH/ in $(( $(date +%s) - _sync_started ))s"
  elif [ -f "$SYNC_STOP_FLAG" ]; then
    sandbox_log "Periodic sync interrupted by shutdown"
  else
    sandbox_log "Periodic sync failed; will retry next cycle"
  fi
  rm -rf "$SYNC_SNAPSHOT_DIR"
  exec 9>&-
  return 0
}

sandbox_periodic_sync_loop() {
  set +e
  _sync_interval="$PERIODIC_SYNC_SECONDS"
  case "$_sync_interval" in ''|*[!0-9]*) _sync_interval=300 ;; esac
  [ "$_sync_interval" -eq 0 ] && return 0
  while true; do
    sleep "$_sync_interval"
    [ -f "$SYNC_STOP_FLAG" ] && break
    sandbox_periodic_sync_once
  done
}

# Called before every shutdown save so the final save never waits behind, or races, a periodic upload.
stop_periodic_sync() {
  : > "$SYNC_STOP_FLAG" 2>/dev/null || true
  for _pid_file in "$SYNC_LOOP_PID_FILE" "$SYNC_CHILD_PID_FILE"; do
    [ -f "$_pid_file" ] || continue
    _pid=$(cat "$_pid_file" 2>/dev/null)
    case "$_pid" in ''|*[!0-9]*) continue ;; esac
    if kill -TERM -"$_pid" 2>/dev/null || kill "$_pid" 2>/dev/null; then
      sandbox_log "Stopped periodic sync process pid=$_pid"
    fi
  done
  rm -f "$SYNC_LOOP_PID_FILE"
}

ARCHIVE_ONCE_DONE=0
ARCHIVE_DONE_FLAG="/tmp/sandbox-archive.done"
ARCHIVE_LOCK_DIR="/tmp/sandbox-archive.lock"

archive_via_api_and_wait() {
  _submit_type="${ARCHIVE_SUBMIT_TYPE:-${BRANCH:-scratch}}"
  _timeout_sec="${ARCHIVE_WAIT_TIMEOUT_SEC:-300}"
  case "$_timeout_sec" in ''|*[!0-9]*) _timeout_sec=300 ;; esac
  [ "$_timeout_sec" -le 0 ] && _timeout_sec=300

  if ! command -v curl >/dev/null 2>&1; then
    sandbox_log "Archive API unavailable: curl not installed"
    return 1
  fi

  if ! kill -0 "$UVICORN_PID" 2>/dev/null; then
    sandbox_log "Archive API unavailable: uvicorn not running"
    return 1
  fi

  sandbox_log "Calling archive endpoint before shutdown (submit_type=${_submit_type}, timeout=${_timeout_sec}s)"
  _archive_resp="$(curl -sS --max-time 10 -H 'Content-Type: application/json' \
    -X POST 'http://127.0.0.1:8001/archive' \
    -d "{\"submit_type\":\"${_submit_type}\"}" 2>/dev/null)" || _archive_resp=""
  _job_id="$(echo "$_archive_resp" | sed -n 's/.*"job_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
  if [ -z "$_job_id" ]; then
    sandbox_log "Archive API call failed or invalid response: ${_archive_resp:-<empty>}"
    return 1
  fi

  _elapsed=0
  _interval=2
  while [ "$_elapsed" -lt "$_timeout_sec" ]; do
    _status_resp="$(curl -sS --max-time 5 "http://127.0.0.1:8001/archive/status/${_job_id}" 2>/dev/null)" || _status_resp=""
    case "$_status_resp" in
      *'"done":true'*|*'"done": true'*)
        case "$_status_resp" in
          *'"success":true'*|*'"success": true'*)
          sandbox_log "Archive endpoint completed successfully (job_id=${_job_id})"
          return 0
          ;;
        esac
        sandbox_log "Archive endpoint completed with failure (job_id=${_job_id}): $_status_resp"
        return 1
        ;;
    esac
    sleep "$_interval"
    _elapsed=$((_elapsed + _interval))
  done

  sandbox_log "Archive endpoint timed out after ${_timeout_sec}s (job_id=${_job_id})"
  return 1
}

notify_update_status_on_auto_stop() {
  if ! command -v curl >/dev/null 2>&1; then
    sandbox_log "Auto-stop status update skipped: curl not installed"
    return 1
  fi

  if [ -z "$USER_ID" ] || [ -z "$SESSION_ID" ]; then
    sandbox_log "Auto-stop status update skipped: USER_ID or SESSION_ID missing"
    return 1
  fi

  if ! kill -0 "$UVICORN_PID" 2>/dev/null; then
    sandbox_log "Auto-stop status update skipped: internal API not running"
    return 1
  fi

  sandbox_log "Auto-stop status update: calling /update-status-from-container"
  _resp="$(curl -sS --max-time 15 \
    -X POST 'http://127.0.0.1:8001/update-status-from-container' 2>/dev/null)" || _resp=""

  if [ -z "$_resp" ]; then
    sandbox_log "Auto-stop status update call failed: empty response"
    return 1
  fi

  sandbox_log "Auto-stop status update response: $_resp"
  return 0
}

archive_before_shutdown_once() {
  stop_periodic_sync
  if [ -f "$ARCHIVE_DONE_FLAG" ]; then
    ARCHIVE_ONCE_DONE=1
    sandbox_log "S3 archive already finished; skipping another copy"
    return 0
  fi
  if [ "$ARCHIVE_ONCE_DONE" -eq 1 ]; then
    return 0
  fi

  # The timer and the main shell can both enter this. The lock makes the
  # second caller wait until the first copy finishes instead of exiting early.
  if ! mkdir "$ARCHIVE_LOCK_DIR" 2>/dev/null; then
    sandbox_log "S3 archive already running; waiting until that copy finishes"
    _waited=0
    _wait_max="${ARCHIVE_LOCK_WAIT_SEC:-3600}"
    case "$_wait_max" in ''|*[!0-9]*) _wait_max=3600 ;; esac
    while [ ! -f "$ARCHIVE_DONE_FLAG" ] && [ -d "$ARCHIVE_LOCK_DIR" ] && [ "$_waited" -lt "$_wait_max" ]; do
      sleep 2
      _waited=$((_waited + 2))
    done
    if [ -f "$ARCHIVE_DONE_FLAG" ]; then
      ARCHIVE_ONCE_DONE=1
      sandbox_log "S3 archive finished while waiting (${_waited}s)"
      return 0
    fi
    sandbox_log "S3 archive lock wait ended without success; taking over the copy"
    rmdir "$ARCHIVE_LOCK_DIR" 2>/dev/null || true
    mkdir "$ARCHIVE_LOCK_DIR" 2>/dev/null || true
  fi

  ARCHIVE_ONCE_DONE=1

  _max_retries="${ARCHIVE_MAX_RETRIES:-10}"
  _retry_delay="${ARCHIVE_RETRY_DELAY_SEC:-3}"
  case "$_max_retries" in ''|*[!0-9]*) _max_retries=10 ;; esac
  case "$_retry_delay" in ''|*[!0-9]*) _retry_delay=3 ;; esac
  [ "$_max_retries" -le 0 ] && _max_retries=10

  _ok=0
  _attempt=1
  while [ "$_attempt" -le "$_max_retries" ]; do
    sandbox_log "Archive attempt ${_attempt}/${_max_retries}"
    if archive_via_api_and_wait; then
      sandbox_log "Archive succeeded via API on attempt ${_attempt}"
      _ok=1
      break
    fi

    sandbox_log "Archive API attempt ${_attempt} failed; trying direct extensions and workspace upload"
    if archive_workspace; then
      sandbox_log "Archive succeeded via direct sync on attempt ${_attempt}"
      _ok=1
      break
    fi

    if [ "$_attempt" -lt "$_max_retries" ]; then
      sandbox_log "Archive attempt ${_attempt} failed; retrying in ${_retry_delay}s"
      sleep "$_retry_delay"
    fi
    _attempt=$((_attempt + 1))
  done

  if [ "$_ok" -eq 1 ]; then
    touch "$ARCHIVE_DONE_FLAG"
    sandbox_log "S3 copy is done"
  else
    sandbox_log "Archive failed after ${_max_retries} attempts; continuing shutdown"
  fi
  rmdir "$ARCHIVE_LOCK_DIR" 2>/dev/null || true
  return 0
}

############################################
# CONFIGURE CODE SERVER
############################################

rm -f /home/coder/.config/code-server/config.yaml
mkdir -p /home/coder/.config/code-server

cat <<EOF > /home/coder/.config/code-server/config.yaml
bind-addr: 0.0.0.0:8081
auth: none
cert: false
EOF

############################################
# CONFIGURE CONTINUE EXTENSION
############################################

mkdir -p /home/coder/.continue
cat <<'EOF' > /home/coder/.continue/config.json
{
  "models": [
    {
      "title": "Claude (Chat)",
      "provider": "anthropic",
      "model": "claude-sonnet-4-20250514",
      "apiKey": ""
    }
  ],
  "tabAutocompleteModel": {
    "title": "Claude (Autocomplete)",
    "provider": "anthropic",
    "model": "claude-haiku-4-5-20251001",
    "apiKey": ""
  }
}
EOF
chown -R coder:coder /home/coder/.continue
sandbox_log "Continue extension configured"

############################################
# RESTRICT USER TO WORKSPACE ONLY
############################################

# Create a restricted .bashrc that prevents navigation outside /workspace
cat <<'BASHRC' > /home/coder/.bashrc
# Restricted shell - user confined to /workspace

# Read by ~/.bash_profile so login shells load this file exactly once. Not exported:
# a nested login shell must load the restrictions again.
SANDBOX_BASHRC_LOADED=1

# Claude memory, history, settings, and login. Must be set before Claude starts.
export CLAUDE_CONFIG_DIR=/workspace/.claude

# SSH sessions (VS Code / Cursor): the same environment as the browser terminal.
if [ -n "${SSH_CONNECTION:-}" ] && [ -r /etc/sandbox/ssh-session.env ]; then
  . /etc/sandbox/ssh-session.env
fi

# Everything below is for interactive shells only. Scripts (for example the VS Code
# server installer that runs over SSH) must keep the normal cd/ls/cat.
case $- in
  *i*) ;;
  *) return ;;
esac

# Always start in /workspace
cd /workspace 2>/dev/null || true

# Add safe directory for git (avoid dubious ownership warning)
git config --global --add safe.directory /workspace 2>/dev/null || true

# Show current path in prompt
export PS1='[coder@sandbox \w]\$ '

# Override cd to restrict navigation
cd() {
  target="${1:-/workspace}"
  
  # Resolve to absolute path
  case "$target" in
    /*) abs_target="$target" ;;
    *)  abs_target="$(pwd)/$target" ;;
  esac
  
  # Try to resolve and check if within /workspace
  resolved="$(builtin cd "$abs_target" 2>/dev/null && pwd)" || resolved=""
  
  case "$resolved" in
    /workspace|/workspace/*)
      builtin cd "$resolved"
      ;;
    *)
      echo "Access denied: You can only access /workspace" >&2
      return 1
      ;;
  esac
}

# Prevent reading files outside /workspace
cat() {
  for arg in "$@"; do
    case "$arg" in
      -*) continue ;;
      /workspace/*|./*|[!/]*) continue ;;
      /etc/sandbox/username|/etc/sandbox/session_id) continue ;;
      /*) echo "Access denied: You can only access files in /workspace" >&2; return 1 ;;
    esac
  done
  command cat "$@"
}

# Prevent listing files outside /workspace  
ls() {
  for arg in "$@"; do
    case "$arg" in
      -*) continue ;;
      /workspace/*|./*|[!/]*) continue ;;
      /*) echo "Access denied: You can only access /workspace" >&2; return 1 ;;
    esac
  done
  command ls "$@"
}
BASHRC

chown coder:coder /home/coder/.bashrc
chmod 644 /home/coder/.bashrc

# Login shells (SSH terminals) read ~/.bash_profile, not ~/.bashrc. Load the same
# restricted .bashrc there, so an SSH terminal matches the browser terminal.
cat <<'BASHPROFILE' > /home/coder/.bash_profile
[ -f "$HOME/.profile" ] && . "$HOME/.profile"
[ -n "${SANDBOX_BASHRC_LOADED:-}" ] || . "$HOME/.bashrc"
BASHPROFILE
chown coder:coder /home/coder/.bash_profile
chmod 644 /home/coder/.bash_profile

############################################
# BLOCK PRIVILEGE ESCALATION FOR CODER
############################################
#
# Base images may grant passwordless sudo to coder.
# Explicitly deny all sudo usage so commands like
# "sudo su" are not allowed in user terminals.
if command -v sudo >/dev/null 2>&1; then
  gpasswd -d coder sudo 2>/dev/null || true
  gpasswd -d coder wheel 2>/dev/null || true
  cat <<'SUDOERS' > /etc/sudoers.d/zzzz-deny-coder
coder ALL=(ALL:ALL) !ALL
SUDOERS
  chmod 440 /etc/sudoers.d/zzzz-deny-coder
  sandbox_log "Privilege escalation disabled for coder (sudo blocked)"
fi

############################################
# RESTORE WORKSPACE FROM S3
############################################

RESTORE_VERIFIED=0
rm -f "$RESTORE_OK_MARKER"

if [ -n "$S3_BUCKET" ] && [ -n "$USER_ID" ] && [ -n "$BRANCH" ]; then

  S3_PREFIX="$USER_ID/$BRANCH"
  sandbox_log "Checking existing workspace in S3: s3://$S3_BUCKET/$S3_PREFIX/"
  # list-objects-v2 succeeds with KeyCount=0 for an empty prefix, unlike `aws s3 ls`
  # which exits non-zero for both "empty" and "S3 error".
  S3_KEY_COUNT=""
  _attempt=1
  while [ "$_attempt" -le 3 ]; do
    if S3_KEY_COUNT=$(aws s3api list-objects-v2 \
        --bucket "$S3_BUCKET" \
        --prefix "$S3_PREFIX/" \
        --max-keys 1 \
        --no-paginate \
        --query KeyCount \
        --output text); then
      case "$S3_KEY_COUNT" in
        ''|*[!0-9]*) sandbox_log "S3 workspace check returned unexpected output (attempt $_attempt/3): $S3_KEY_COUNT" ;;
        *) break ;;
      esac
    else
      sandbox_log "S3 workspace check failed (attempt $_attempt/3)"
    fi
    S3_KEY_COUNT=""
    _attempt=$((_attempt + 1))
    if [ "$_attempt" -le 3 ]; then
      sleep 5
    fi
  done

  if [ -z "$S3_KEY_COUNT" ]; then
    sandbox_log "ERROR: cannot read s3://$S3_BUCKET/$S3_PREFIX/ after 3 attempts; refusing to start with an empty workspace"
    exit 1
  fi

  if [ "$S3_KEY_COUNT" -gt 0 ]; then
    sandbox_log "Restoring workspace from S3: s3://$S3_BUCKET/$S3_PREFIX/"
    rm -rf "$WORKSPACE"/*
    rm -rf "$WORKSPACE"/.[!.]* 2>/dev/null || true

    if ! aws s3 sync \
      "s3://$S3_BUCKET/$S3_PREFIX/" \
      "$WORKSPACE/"; then
      sandbox_log "ERROR: workspace download from S3 failed; refusing to start with a partial workspace"
      exit 1
    fi

    FILE_COUNT=$(find "$WORKSPACE" -type f | wc -l)
    sandbox_log "Workspace restored: $FILE_COUNT files"

    # aws s3 sync runs as root, so restored files/dirs are root-owned.
    # Always hand the full workspace back to coder before code-server starts,
    # otherwise create/edit/delete fails in a half-working way after restart.
    chown -R coder:coder "$WORKSPACE" 2>/dev/null || true
    if [ -d "$WORKSPACE/.git" ]; then
      chmod -R u+rwX "$WORKSPACE/.git" 2>/dev/null || true
      sandbox_log "Ensured writable git metadata for coder: $WORKSPACE/.git"
    fi
    sandbox_log "Restored workspace ownership to coder:coder"
  else
    sandbox_log "No workspace in S3 for s3://$S3_BUCKET/$S3_PREFIX/ (new workspace)"
  fi
  RESTORE_VERIFIED=1

  # Restore full code-server user data first (contains login/session metadata)
  VSCODE_USER_DATA_TARBALL="s3://$S3_BUCKET/$USER_ID/vscode-user-data.tar.gz"
  if aws s3 ls "$VSCODE_USER_DATA_TARBALL" >/dev/null 2>&1; then
    sandbox_log "Restoring VS Code user data from S3 tarball..."
    aws s3 cp "$VSCODE_USER_DATA_TARBALL" /tmp/vscode-user-data.tar.gz --only-show-errors
    mkdir -p /home/coder/.local/share/
    if tar xzf /tmp/vscode-user-data.tar.gz -C /home/coder/.local/share/; then
      sandbox_log "VS Code user data restored"
    else
      sandbox_log "WARNING: VS Code user data tarball is corrupted (tar failed). Skipping."
    fi
    chown -R coder:coder /home/coder/.local/share/code-server/ 2>/dev/null || true
    rm -f /tmp/vscode-user-data.tar.gz
  else
    sandbox_log "No VS Code user data tarball in S3"
  fi

  # Restore VS Code extensions from S3 tarball (tar preserves permissions natively)
  VSCODE_EXT_TARBALL="s3://$S3_BUCKET/$USER_ID/vscode-extensions.tar.gz"
  if aws s3 ls "$VSCODE_EXT_TARBALL" >/dev/null 2>&1; then
    sandbox_log "Restoring VS Code extensions from S3 tarball..."
    _ext_dir=/home/coder/.local/share/code-server/extensions
    _ext_tgz=$(mktemp /tmp/vscode-extensions-restore-XXXXXX)
    _ext_stage=$(mktemp -d /tmp/vscode-extensions-stage-XXXXXX)
    mkdir -p "$_ext_dir"
    # Extract into a staging dir first: a truncated tarball must not leave
    # half-written, root-owned files in the live extensions folder.
    if aws s3 cp "$VSCODE_EXT_TARBALL" "$_ext_tgz" --only-show-errors \
      && tar xzf "$_ext_tgz" -C "$_ext_stage"; then
      for _e in "$_ext_stage"/* "$_ext_stage"/.[!.]*; do
        [ -e "$_e" ] || continue
        _n=$(basename "$_e")
        rm -rf "${_ext_dir:?}/$_n" \
          && mv "$_e" "$_ext_dir/$_n" \
          || sandbox_log "WARNING: could not restore extension entry $_n"
      done
      sandbox_log "VS Code extensions restored (permissions preserved)"
    else
      sandbox_log "WARNING: VS Code extensions tarball is corrupted (tar failed). Using image defaults."
    fi
    chown -R coder:coder "$_ext_dir" 2>/dev/null || true
    rm -rf "$_ext_tgz" "$_ext_stage"
  else
    sandbox_log "No VS Code extensions tarball in S3, using image defaults"
  fi

  # Backward compatibility: restore legacy user-state tarball when present
  VSCODE_STATE_TARBALL="s3://$S3_BUCKET/$USER_ID/vscode-user-state.tar.gz"
  if aws s3 ls "$VSCODE_STATE_TARBALL" >/dev/null 2>&1; then
    sandbox_log "Restoring legacy VS Code user state from S3 tarball..."
    aws s3 cp "$VSCODE_STATE_TARBALL" /tmp/vscode-user-state.tar.gz --only-show-errors
    mkdir -p /home/coder/.local/share/code-server/
    if tar xzf /tmp/vscode-user-state.tar.gz -C /home/coder/.local/share/code-server/; then
      chown -R coder:coder /home/coder/.local/share/code-server/User/ /home/coder/.local/share/code-server/Machine/ 2>/dev/null || true
      sandbox_log "Legacy VS Code user state restored"
    else
      sandbox_log "WARNING: Legacy VS Code user state tarball is corrupted (tar failed). Skipping."
    fi
    rm -f /tmp/vscode-user-state.tar.gz
  fi

fi

############################################
# ENSURE AUTO-SAVE + PYTHON INTERPRETER IN USER SETTINGS
############################################

USER_SETTINGS_FILE=/home/coder/.local/share/code-server/User/settings.json
if [ -f "$USER_SETTINGS_FILE" ]; then
  if "$SANDBOX_PYTHON" - "$USER_SETTINGS_FILE" "$PYTHON_CMD" <<'PY'
import json, sys
path, user_python = sys.argv[1], sys.argv[2]
with open(path) as f:
    settings = json.load(f)
settings.setdefault("files.autoSave", "afterDelay")
settings.setdefault("files.autoSaveDelay", 1000)
# Run button uses $PYTHON_CMD (EFS venv). Forced every start: settings restored
# from S3 may still hold an older interpreter path.
settings["python.defaultInterpreterPath"] = user_python
settings.pop("python.pythonPath", None)
with open(path, "w") as f:
    json.dump(settings, f, indent=2)
PY
  then
    chown coder:coder "$USER_SETTINGS_FILE" 2>/dev/null || true
    sandbox_log "Auto-save and Python interpreter ($PYTHON_CMD) set in $USER_SETTINGS_FILE"
  else
    sandbox_log "WARNING: could not update auto-save in $USER_SETTINGS_FILE (not plain JSON?)"
  fi
fi

############################################
# CLONE REPO IF EMPTY
############################################

if [ -z "$(ls -A "$WORKSPACE" 2>/dev/null)" ]; then
  sandbox_log "Cloning repository..."
  git clone https://github.com/methodtechadmin/mtech-library.git "$WORKSPACE"
  chown -R coder:coder "$WORKSPACE"
  if [ -d "$WORKSPACE/.git" ]; then
    chmod -R u+rwX "$WORKSPACE/.git" 2>/dev/null || true
  fi
  sandbox_log "Repository cloned"
fi

if [ "$RESTORE_VERIFIED" = "1" ]; then
  : > "$RESTORE_OK_MARKER"
  sandbox_log "Workspace restore confirmed: $RESTORE_OK_MARKER"
fi

if [ -n "${ECS_CONTAINER_METADATA_URI_V4:-}" ]; then
  SANDBOX_TASK_ARN=$(curl -sS --max-time 5 "${ECS_CONTAINER_METADATA_URI_V4}/task" 2>/dev/null \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("TaskARN", ""))' 2>/dev/null) || SANDBOX_TASK_ARN=""
fi
if [ -n "$SANDBOX_TASK_ARN" ]; then
  printf '%s' "$SANDBOX_TASK_ARN" > "$TASK_ARN_FILE"
  sandbox_log "Task ARN: $SANDBOX_TASK_ARN"
  # Claim the workspace only after a confirmed restore, so older containers stop saving over it.
  if [ "$RESTORE_VERIFIED" = "1" ]; then
    if printf '%s' "$SANDBOX_TASK_ARN" | aws s3 cp - "s3://$S3_BUCKET/$USER_ID/.active-task" --only-show-errors; then
      sandbox_log "Active task marker written: s3://$S3_BUCKET/$USER_ID/.active-task"
    else
      sandbox_log "WARNING: could not write active task marker"
    fi
  fi
else
  sandbox_log "WARNING: ECS task ARN unknown; container ownership checks disabled"
fi

############################################
# OPTIONAL SAFE GIT SYNC (NO HARD RESET)
############################################
#
# By default, we update workspace from remote when it's a git repo.
# Set ENABLE_GIT_PULL=false to disable.
# This keeps local/S3 changes by using pull --rebase and skips
# automatic destructive reset behavior.
if [ -d "$WORKSPACE/.git" ] && [ "${ENABLE_GIT_PULL:-true}" = "true" ]; then
  sandbox_log "Safe git sync enabled, attempting safe git sync (ENABLE_GIT_PULL='${ENABLE_GIT_PULL:-<default:true>}')"
  cd "$WORKSPACE"

  # Ensure repository operations are allowed in this container context.
  git config --global --add safe.directory "$WORKSPACE" 2>/dev/null || true

  _current_branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo main)"
  _pull_target="${GIT_PULL_BRANCH:-$_current_branch}"

  git fetch origin 2>/dev/null || true
  # Local edits to tracked files are discarded into the stash so the pull is not blocked.
  if git -c user.name=sandbox -c user.email=sandbox@localhost stash; then
    sandbox_log "Local changes stashed before git pull"
  else
    sandbox_log "WARNING: git stash failed; attempting pull anyway"
  fi
  if git pull --rebase origin "$_pull_target"; then
    sandbox_log "Safe git pull complete (branch=$_pull_target)"
  else
    sandbox_log "WARNING: Safe git pull failed (branch=$_pull_target). Keeping existing workspace unchanged."
    git rebase --abort 2>/dev/null || true
  fi

  # Keep coder ownership for normal user operations (git pull can create root-owned files).
  chown -R coder:coder "$WORKSPACE" 2>/dev/null || true
  cd /
else
  if [ ! -d "$WORKSPACE/.git" ]; then
    sandbox_log "Safe git sync skipped: no git repo at $WORKSPACE/.git"
  elif [ "${ENABLE_GIT_PULL:-true}" != "true" ]; then
    sandbox_log "Safe git sync skipped: ENABLE_GIT_PULL disabled (value='${ENABLE_GIT_PULL:-}')"
  else
    sandbox_log "Safe git sync skipped: condition not met (ENABLE_GIT_PULL='${ENABLE_GIT_PULL:-}', has_git_dir=$( [ -d "$WORKSPACE/.git" ] && echo yes || echo no ))"
  fi
  # Even when git sync is skipped, ensure coder owns everything after S3/clone.
  chown -R coder:coder "$WORKSPACE" 2>/dev/null || true
fi

############################################
# CLAUDE CONFIG ON THE PERSISTED WORKSPACE
############################################
# /home/coder is wiped on restart. CLAUDE_CONFIG_DIR points Claude at
# /workspace/.claude, which S3 sync restores with the rest of the workspace.
# One Linux user per sandbox (coder); workspaces are already isolated by USER_ID.

mkdir -p "$WORKSPACE/.claude"
chown coder:coder "$WORKSPACE/.claude"
chmod 700 "$WORKSPACE/.claude"

if [ -d "$WORKSPACE/.git" ]; then
  mkdir -p "$WORKSPACE/.git/info"
  if [ -f "$WORKSPACE/.git/info/exclude" ]; then
    grep -qxF '.claude/' "$WORKSPACE/.git/info/exclude" 2>/dev/null \
      || echo '.claude/' >> "$WORKSPACE/.git/info/exclude"
  else
    echo '.claude/' > "$WORKSPACE/.git/info/exclude"
  fi
  if [ -f "$WORKSPACE/.gitignore" ]; then
    grep -qxF '.claude/' "$WORKSPACE/.gitignore" 2>/dev/null \
      || echo '.claude/' >> "$WORKSPACE/.gitignore"
  else
    echo '.claude/' > "$WORKSPACE/.gitignore"
  fi
  chown coder:coder "$WORKSPACE/.gitignore" "$WORKSPACE/.git/info/exclude" 2>/dev/null || true
  sandbox_log "Claude config dir ready; .claude/ ignored by git"
else
  sandbox_log "Claude config dir ready at $WORKSPACE/.claude"
fi

############################################
# PROTECT READ-ONLY FILES IN WORKSPACE
############################################

# List of files/patterns that should be read-only (user can import but not edit)
# These are library files the user should use but not modify
READONLY_FILES="
abstract_factor.py
"

sandbox_log "Setting read-only permissions on protected files..."
for pattern in $READONLY_FILES; do
  # Find all matching files recursively
  find "$WORKSPACE" -name "$pattern" -type f 2>/dev/null | while read -r file; do
    if [ -f "$file" ]; then
      chown root:root "$file"
      chmod 444 "$file"
      sandbox_log "Protected (read-only): $file"
    fi
  done
done

############################################
# CHECK PYTHON PACKAGES (NO INSTALL - USE EFS)
############################################

_missing_pkgs=""
"$SANDBOX_PYTHON" -c "import boto3" 2>/dev/null || _missing_pkgs="$_missing_pkgs boto3"
"$SANDBOX_PYTHON" -c "import fastapi" 2>/dev/null || _missing_pkgs="$_missing_pkgs fastapi"
"$SANDBOX_PYTHON" -c "import uvicorn" 2>/dev/null || _missing_pkgs="$_missing_pkgs uvicorn"

if [ -n "$_missing_pkgs" ]; then
  sandbox_log "WARNING: Missing packages:$_missing_pkgs - attempting install"
  if "$SANDBOX_PYTHON" -m pip --version >/dev/null 2>&1; then
    "$SANDBOX_PYTHON" -m pip install --no-cache-dir $_missing_pkgs 2>&1 | tail -1 || true
  else
    curl -fsSL https://bootstrap.pypa.io/get-pip.py -o /tmp/get-pip.py && \
      "$SANDBOX_PYTHON" /tmp/get-pip.py --user && \
      "$SANDBOX_PYTHON" -m pip install --user --no-cache-dir $_missing_pkgs || \
      sandbox_log "ERROR: Could not install packages. API may fail to start."
  fi
fi

############################################
# START ARCHIVE API (CONTAINER PYTHON, EFS PACKAGES VIA setup.sh)
############################################

cd /app

sandbox_log "Starting archive API..."
"$SANDBOX_PYTHON" -m uvicorn internal_api:app \
  --host 0.0.0.0 \
  --port 8001 \
  --log-level info &
UVICORN_PID=$!
sandbox_log "Archive API started (pid=$UVICORN_PID)"

############################################
# START NGINX (PUBLIC ENTRYPOINT)
############################################

sandbox_log "Starting NGINX..."
nginx -g "daemon off;" &
NGINX_PID=$!
sandbox_log "NGINX started (pid=$NGINX_PID)"

############################################
# SSH ACCESS (VS Code / Cursor through the SSH gateway)
############################################
#
# Users connect with `ssh <session_id>@<gateway>`. The gateway checks the user's own
# key and then connects here as `coder` with its gateway key. sshd here trusts that
# one key only, so the container is never reachable with a user's key directly.
#
# SSH sessions get exactly the browser terminal's rights: user coder, no root, no
# sudo, the same file permissions, the same restricted .bashrc and the same
# environment. Port forwarding is limited to this container's localhost (VS Code
# needs it), so SSH cannot be used to reach other hosts on the network.
#
# Off unless the API passes SANDBOX_GATEWAY_SSH_PUBKEY. Any failure here only
# disables SSH; the browser IDE still starts.

SSHD_PID=""
SSH_ACTIVITY_PID=""
SSHD_CONFIG=/etc/ssh/sandbox_sshd_config
SSH_AUTH_KEYS_DIR=/etc/ssh/sandbox_authorized_keys
SSH_SESSION_ENV=/etc/sandbox/ssh-session.env
SANDBOX_API_BASE="${SANDBOX_API_BASE:-https://api.methodtech.in}"

# Same environment as the browser terminal (code-server inherits this shell's
# environment), minus per-login values that sshd sets itself.
write_ssh_session_env() {
  "$SANDBOX_PYTHON" - "$SSH_SESSION_ENV" <<'PY'
import os, shlex, sys
skip = {
    "HOME", "USER", "LOGNAME", "SHELL", "PWD", "OLDPWD", "SHLVL", "_", "TERM",
    "MAIL", "HOSTNAME", "SANDBOX_GATEWAY_SSH_PUBKEY",
}
lines = [
    f"export {k}={shlex.quote(v)}"
    for k, v in sorted(os.environ.items())
    if k not in skip and k.isidentifier()
]
lines.append("export CLAUDE_CONFIG_DIR=/workspace/.claude")
with open(sys.argv[1], "w") as f:
    f.write("\n".join(lines) + "\n")
PY
  chown root:coder "$SSH_SESSION_ENV"
  chmod 640 "$SSH_SESSION_ENV"
}

# VS Code / Cursor over SSH read machine settings from their own server folders,
# not from code-server's. Give them the same settings as the browser IDE.
write_remote_editor_settings() {
  for _server_dir in /home/coder/.vscode-server /home/coder/.cursor-server; do
    mkdir -p "$_server_dir/data/Machine"
    cp "$USER_SETTINGS_FILE" "$_server_dir/data/Machine/settings.json" 2>/dev/null || true
    chown -R coder:coder "$_server_dir"
  done
}

# The browser IDE has no Copilot. VS Code / Cursor over SSH can install it into their
# own server folders, so remove it there as well. rm does not follow symlinks.
remove_remote_copilot() {
  for _ext_dir in /home/coder/.vscode-server/extensions /home/coder/.cursor-server/extensions; do
    [ -d "$_ext_dir" ] || continue
    find "$_ext_dir" -mindepth 1 -maxdepth 1 -iname 'github.copilot*' -exec rm -rf {} + 2>/dev/null || true
  done
}

start_sandbox_sshd() {
  _pubkey=$(printf '%s' "$SANDBOX_GATEWAY_SSH_PUBKEY" | tr -d '\r\n')
  mkdir -p /run/sshd "$SSH_AUTH_KEYS_DIR"
  chmod 755 "$SSH_AUTH_KEYS_DIR"
  # Root-owned: coder can read it but cannot add keys.
  printf 'restrict,pty,port-forwarding %s\n' "$_pubkey" > "$SSH_AUTH_KEYS_DIR/coder"
  chown root:root "$SSH_AUTH_KEYS_DIR/coder"
  chmod 644 "$SSH_AUTH_KEYS_DIR/coder"
  if ! ssh-keygen -l -f "$SSH_AUTH_KEYS_DIR/coder" >/dev/null 2>&1; then
    sandbox_log "WARNING: SANDBOX_GATEWAY_SSH_PUBKEY is not a valid public key; SSH disabled"
    rm -f "$SSH_AUTH_KEYS_DIR/coder"
    return 1
  fi

  # Host keys are made per container (the image ships none). Only the ed25519 key
  # is served: it is the one reported to the API, and the gateway checks it strictly.
  # Serving ecdsa/rsa too lets the gateway negotiate one of those (Go prefers
  # ecdsa), which never matches known_hosts and fails as "Permission denied".
  ssh-keygen -A >/dev/null 2>&1 || true

  # A locked account ("!" password) cannot log in with keys when PAM is off.
  # "*" keeps password login impossible but allows key login.
  usermod -p '*' coder 2>/dev/null || true

  cat > "$SSHD_CONFIG" <<'EOF'
Port 22
ListenAddress 0.0.0.0
HostKey /etc/ssh/ssh_host_ed25519_key
PidFile /run/sshd.pid
UsePAM no

# Only coder (the browser IDE user), only with the gateway key.
PermitRootLogin no
AllowUsers coder
AuthenticationMethods publickey
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
HostbasedAuthentication no
AuthorizedKeysFile /etc/ssh/sandbox_authorized_keys/%u
StrictModes yes
PermitUserEnvironment no
PermitUserRC no

# VS Code needs local forwarding to its server on 127.0.0.1. Nothing else.
AllowTcpForwarding local
PermitOpen 127.0.0.1:* localhost:*
PermitListen none
AllowStreamLocalForwarding no
AllowAgentForwarding no
X11Forwarding no
PermitTunnel no
GatewayPorts no

Subsystem sftp internal-sftp
ClientAliveInterval 30
ClientAliveCountMax 4
LogLevel INFO
EOF
  chmod 644 "$SSHD_CONFIG"

  write_ssh_session_env || sandbox_log "WARNING: could not write $SSH_SESSION_ENV"
  # Login shells (and VS Code's environment probe) load the session environment.
  printf '%s\n' "[ -n \"\${SSH_CONNECTION:-}\" ] && [ -r $SSH_SESSION_ENV ] && . $SSH_SESSION_ENV" \
    > /etc/profile.d/zz-sandbox-ssh-session.sh
  chmod 644 /etc/profile.d/zz-sandbox-ssh-session.sh
  write_remote_editor_settings

  # VS Code / Cursor over SSH can open any folder, including "/". Make "/" unlistable
  # for coder (711: paths still work, so programs run normally, but its contents
  # cannot be browsed). /workspace and /home/coder are unchanged. Mounts such as
  # /efs are left alone: they are shared with other containers.
  chmod 711 / 2>/dev/null || sandbox_log "WARNING: could not make / unlistable"

  if ! /usr/sbin/sshd -t -f "$SSHD_CONFIG" 2>/tmp/sshd-config-check.log; then
    sandbox_log "WARNING: sshd config check failed; SSH disabled: $(head -c 500 /tmp/sshd-config-check.log)"
    return 1
  fi
  /usr/sbin/sshd -D -e -f "$SSHD_CONFIG" &
  SSHD_PID=$!
  sandbox_log "sshd started for gateway access (pid=$SSHD_PID)"
}

# Tell the API this container's SSH host key. The gateway pins it, so a route can
# only ever reach this exact container (never another user's container that later
# gets the same private IP). Until this succeeds the gateway has no route here.
report_ssh_host_key() {
  _host_key=$(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null) || _host_key=""
  if [ -z "$_host_key" ]; then
    sandbox_log "WARNING: no ed25519 host key to report; SSH routes will not be created"
    return 1
  fi
  _hk_payload=$("$SANDBOX_PYTHON" -c 'import json,sys; print(json.dumps({"USER_ID": sys.argv[1], "SESSION_ID": sys.argv[2], "TASK_ARN": sys.argv[3], "HOST_KEY": sys.argv[4]}))' \
    "$USER_ID" "$SESSION_ID" "$SANDBOX_TASK_ARN" "$_host_key")
  _attempt=1
  while [ "$_attempt" -le 60 ]; do
    _code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
      -H 'Content-Type: application/json' -d "$_hk_payload" \
      "$SANDBOX_API_BASE/api/v1/sandbox/container-ssh-host-key/" 2>/dev/null) || _code="error"
    if [ "$_code" = "200" ]; then
      sandbox_log "SSH host key reported to API"
      return 0
    fi
    sleep 5
    _attempt=$((_attempt + 1))
  done
  sandbox_log "WARNING: could not report SSH host key (last http=$_code); SSH routes will not be created"
  return 1
}

# While someone is connected over SSH, tell the API the sandbox is in use, so a user
# working only in VS Code / Cursor (no browser tab sending heartbeats) is not
# stopped as idle.
sandbox_ssh_activity_loop() {
  _interval="${SSH_ACTIVITY_PING_SECONDS:-60}"
  case "$_interval" in ''|*[!0-9]*|0) _interval=60 ;; esac
  _payload=$("$SANDBOX_PYTHON" -c 'import json,sys; print(json.dumps({"USER_ID": sys.argv[1], "SESSION_ID": sys.argv[2], "TASK_ARN": sys.argv[3]}))' \
    "$USER_ID" "$SESSION_ID" "$SANDBOX_TASK_ARN")
  report_ssh_host_key || true
  while :; do
    sleep "$_interval"
    remove_remote_copilot
    # Per-session sshd processes run as coder ("sshd-session" on newer OpenSSH).
    if pgrep -u coder -x 'sshd|sshd-session' >/dev/null 2>&1; then
      _code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
        -H 'Content-Type: application/json' -d "$_payload" \
        "$SANDBOX_API_BASE/api/v1/sandbox/container-heartbeat/" 2>/dev/null) || _code="error"
      [ "$_code" = "200" ] || sandbox_log "SSH activity ping failed (http=$_code)"
    fi
  done
}

if [ -n "${SANDBOX_GATEWAY_SSH_PUBKEY:-}" ]; then
  if [ -x /usr/sbin/sshd ]; then
    start_sandbox_sshd || sandbox_log "WARNING: SSH access not started"
    if [ -n "$SSHD_PID" ] && [ -n "$SANDBOX_TASK_ARN" ] && [ -n "$USER_ID" ] && [ -n "$SESSION_ID" ]; then
      sandbox_ssh_activity_loop &
      SSH_ACTIVITY_PID=$!
      sandbox_log "SSH activity ping loop started (pid=$SSH_ACTIVITY_PID)"
    elif [ -n "$SSHD_PID" ]; then
      sandbox_log "WARNING: SSH disabled for users: task ARN, USER_ID or SESSION_ID missing, so the host key cannot be reported"
    fi
  else
    sandbox_log "WARNING: SANDBOX_GATEWAY_SSH_PUBKEY set but sshd is not installed in this image"
  fi
else
  sandbox_log "SSH access disabled (SANDBOX_GATEWAY_SSH_PUBKEY not set)"
fi

############################################
# START CODE SERVER
############################################

# Do not exec: stay PID 1 so we can log signals, forward TERM to children, and log exit code.
forward_signal_to_children() {
  _sig="$1"
  ARCHIVE_TRIGGER_SOURCE="signal-${_sig}"
  sandbox_log "signal ${_sig}: uploading workspace to S3 before exit"
  archive_before_shutdown_once
  sandbox_log "signal ${_sig}: S3 step finished; stopping code-server pid=${CODE_SERVER_PID:-?}, uvicorn pid=${UVICORN_PID:-?}, nginx pid=${NGINX_PID:-?}"
  kill -"${_sig}" "$CODE_SERVER_PID" 2>/dev/null || true
  kill -"${_sig}" "$UVICORN_PID" 2>/dev/null || true
  kill -"${_sig}" "$NGINX_PID" 2>/dev/null || true
  [ -n "$SSHD_PID" ] && kill -"${_sig}" "$SSHD_PID" 2>/dev/null || true
  [ -n "$SSH_ACTIVITY_PID" ] && kill "$SSH_ACTIVITY_PID" 2>/dev/null || true
}

trap 'forward_signal_to_children TERM' TERM
trap 'forward_signal_to_children INT' INT

# Auto-stop sandbox after a TTL (default 6 hours = 21600s).
# Override with AUTO_STOP_SECONDS; set to 0 to disable.
case "$AUTO_STOP_SECONDS" in
  ''|*[!0-9]*) AUTO_STOP_SECONDS=21600 ;;
esac
if [ "$AUTO_STOP_SECONDS" -gt 0 ]; then
  (
    sleep "$AUTO_STOP_SECONDS"
    ARCHIVE_TRIGGER_SOURCE="auto-stop-timeout"
    sandbox_log "Auto-stop timer reached (${AUTO_STOP_SECONDS}s). Uploading workspace to S3 before Django status update."
    archive_before_shutdown_once
    if [ -f "$ARCHIVE_DONE_FLAG" ]; then
      sandbox_log "Auto-stop: S3 copy finished. Calling Django update-status."
    else
      sandbox_log "Auto-stop: S3 copy did not succeed. Calling Django update-status after the archive attempt."
    fi
    notify_update_status_on_auto_stop || true
    sandbox_log "Auto-stop: Django status update finished. Sending TERM so the container exits."
    kill -TERM 1 2>/dev/null || true
  ) &
  AUTO_STOP_PID=$!
  sandbox_log "Auto-stop timer enabled (${AUTO_STOP_SECONDS}s, pid=$AUTO_STOP_PID)"
else
  sandbox_log "Auto-stop timer disabled (AUTO_STOP_SECONDS=$AUTO_STOP_SECONDS)"
fi

sandbox_log "Removing GitHub Copilot extensions..."
su -s /bin/bash coder -c "code-server --uninstall-extension GitHub.copilot 2>/dev/null || true"
su -s /bin/bash coder -c "code-server --uninstall-extension GitHub.copilot-chat 2>/dev/null || true"
su -s /bin/bash coder -c "code-server --uninstall-extension github.copilot 2>/dev/null || true"
su -s /bin/bash coder -c "code-server --uninstall-extension github.copilot-chat 2>/dev/null || true"
su -s /bin/bash coder -c "rm -rf /home/coder/.local/share/code-server/extensions/GitHub.copilot* 2>/dev/null || true"
su -s /bin/bash coder -c "rm -rf /home/coder/.local/share/code-server/extensions/github.copilot* 2>/dev/null || true"
sandbox_log "GitHub Copilot extensions removed"

# Runs after the S3 restore, whose extensions.json does not list bundled extensions.
for _vsix in /opt/sandbox-extensions/*.vsix; do
  [ -f "$_vsix" ] || continue
  if su -s /bin/bash coder -c "code-server --install-extension '$_vsix'" >/dev/null 2>&1; then
    sandbox_log "Bundled extension installed: $(basename "$_vsix")"
  else
    sandbox_log "WARNING: bundled extension install failed: $(basename "$_vsix")"
  fi
done

sandbox_log "Starting code-server as coder user..."
su -s /bin/bash coder -c "export CLAUDE_CONFIG_DIR=/workspace/.claude; cd /workspace && code-server \
  --bind-addr 0.0.0.0:8081 \
  --auth none \
  --config /home/coder/.config/code-server/config.yaml \
  --user-data-dir /home/coder/.local/share/code-server \
  /workspace" &
CODE_SERVER_PID=$!
sandbox_log "Code-server started (pid=$CODE_SERVER_PID)"

sandbox_diag_snapshot "post-start"
sandbox_diag_loop "$UVICORN_PID" "$CODE_SERVER_PID" &
SANDBOX_DIAG_LOOP_PID=$!
sandbox_log "background diag loop pid=$SANDBOX_DIAG_LOOP_PID"

rm -f "$SYNC_STOP_FLAG" "$SYNC_CHILD_PID_FILE"
case "$PERIODIC_SYNC_SECONDS" in ''|*[!0-9]*) PERIODIC_SYNC_SECONDS=300 ;; esac
if [ "$PERIODIC_SYNC_SECONDS" -eq 0 ]; then
  sandbox_log "Periodic workspace sync disabled (PERIODIC_SYNC_SECONDS=0)"
elif [ -z "$S3_BUCKET" ] || [ -z "$USER_ID" ] || [ -z "$BRANCH" ]; then
  sandbox_log "Periodic workspace sync disabled: S3_BUCKET, USER_ID or BRANCH missing"
elif ! command -v rsync >/dev/null 2>&1 || ! command -v flock >/dev/null 2>&1; then
  sandbox_log "WARNING: periodic workspace sync disabled: rsync or flock not installed"
else
  sandbox_periodic_sync_loop &
  echo "$!" > "$SYNC_LOOP_PID_FILE"
  sandbox_log "Periodic workspace sync every ${PERIODIC_SYNC_SECONDS}s (pid=$!)"
fi

set +e
wait "$CODE_SERVER_PID"
CS_EXIT=$?
set -e

sandbox_log "code-server process ended: exit_code=$CS_EXIT (128+n often signal n; 137=SIGKILL often OOM killer)"
ARCHIVE_TRIGGER_SOURCE="${ARCHIVE_TRIGGER_SOURCE:-process-exit}"
archive_before_shutdown_once
if kill -0 "$UVICORN_PID" 2>/dev/null; then
  sandbox_log "after code-server exit: uvicorn still running pid=$UVICORN_PID"
else
  sandbox_log "after code-server exit: uvicorn not running (may have exited earlier)"
fi
if kill -0 "$NGINX_PID" 2>/dev/null; then
  sandbox_log "after code-server exit: nginx still running pid=$NGINX_PID"
else
  sandbox_log "after code-server exit: nginx not running (may have exited earlier)"
fi
sandbox_diag_snapshot "code-server-exit-$CS_EXIT"
kill "$SANDBOX_DIAG_LOOP_PID" 2>/dev/null || true
kill "$AUTO_STOP_PID" 2>/dev/null || true
kill "$NGINX_PID" 2>/dev/null || true
kill "$UVICORN_PID" 2>/dev/null || true
[ -n "$SSHD_PID" ] && kill "$SSHD_PID" 2>/dev/null || true
[ -n "$SSH_ACTIVITY_PID" ] && kill "$SSH_ACTIVITY_PID" 2>/dev/null || true
exit "$CS_EXIT"