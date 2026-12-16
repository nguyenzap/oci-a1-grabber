#!/usr/bin/env bash
# Resize an existing A1 instance to the Always Free size (default 2 OCPU / 12 GB),
# retrying while Oracle reports "Out of host capacity".
# Note: a successful resize reboots the instance.
set -uo pipefail

export PATH="$HOME/bin:$HOME/.local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/config.env"
if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck source=/dev/null
  source "$CONFIG_FILE"
fi

DISPLAY_NAME="${DISPLAY_NAME:-oracle-free-a1}"
INSTANCE_ID="${INSTANCE_ID:-}"
OCPUS="${OCPUS:-2}"
MEMORY_GB="${MEMORY_GB:-12}"
RETRY_SECONDS="${RETRY_SECONDS:-60}"
MAX_RUNTIME_SECONDS="${MAX_RUNTIME_SECONDS:-0}"
NTFY_TOPIC="${NTFY_TOPIC:-}"
LOG_FILE="${LOG_FILE:-$SCRIPT_DIR/resize-instance.log}"

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG_FILE"; }
notify() { [[ -n "$NTFY_TOPIC" ]] && curl -s -o /dev/null -d "$1" "https://ntfy.sh/$NTFY_TOPIC" || true; }
check_max_runtime() {
  if (( MAX_RUNTIME_SECONDS > 0 && SECONDS >= MAX_RUNTIME_SECONDS )); then
    log "Max runtime reached, exiting; next scheduled run will continue"
    exit 0
  fi
}

command -v oci >/dev/null 2>&1 || { log "ERROR: 'oci' CLI not found in PATH."; exit 1; }

for num_var in OCPUS MEMORY_GB RETRY_SECONDS MAX_RUNTIME_SECONDS; do
  [[ "${!num_var}" =~ ^[0-9]+$ ]] || { log "ERROR: '$num_var' must be a non-negative integer (got '${!num_var}')."; exit 1; }
done

# A1 limit: max 4 OCPUs / 24 GB (anything above 2 OCPU / 12 GB is free only on Pay As You Go: 3,000 OCPU-h + 18,000 GB-h/mo; Free Tier is 2 OCPU / 12 GB).
if (( OCPUS < 1 || OCPUS > 4 || MEMORY_GB < 1 || MEMORY_GB > 24 )); then
  log "ERROR: Refusing: ${OCPUS} OCPU / ${MEMORY_GB} GB exceeds max 4 OCPU / 24 GB (anything above 2 OCPU / 12 GB is free only on Pay As You Go)."
  exit 1
fi

# Find the instance by display name if no ID was given.
if [[ -z "$INSTANCE_ID" ]]; then
  [[ -n "${COMPARTMENT_ID:-}" ]] || { log "ERROR: set INSTANCE_ID or COMPARTMENT_ID."; exit 1; }
  find_out="$(oci compute instance list \
    --compartment-id "$COMPARTMENT_ID" \
    --display-name "$DISPLAY_NAME" \
    --all \
    --query "data[?\"lifecycle-state\"!='TERMINATED' && \"lifecycle-state\"!='TERMINATING'].id" \
    --raw-output 2>&1)"
  if (( $? != 0 )); then
    log "ERROR: Failed to list instances:"; log "$find_out"
    notify "OCI A1 resize failed (auth/config error): $find_out"
    exit 1
  fi
  mapfile -t ids < <(printf '%s\n' "$find_out" | grep -Eo 'ocid1\.instance\.[^[:space:]"]+')
  if (( ${#ids[@]} != 1 )); then
    log "ERROR: Expected exactly 1 instance named '$DISPLAY_NAME', found ${#ids[@]}. Set INSTANCE_ID."
    exit 1
  fi
  INSTANCE_ID="${ids[0]}"
fi

current_size() {
  oci compute instance get --instance-id "$INSTANCE_ID" \
    --query 'data."shape-config".[ocpus, "memory-in-gbs"]' --raw-output 2>/dev/null \
    | tr -d '[] \n' | sed 's/\.0\b//g'
}

target="${OCPUS},${MEMORY_GB}"
log "Resizing $INSTANCE_ID to ${OCPUS} OCPU / ${MEMORY_GB} GB."

attempt=0
while true; do
  check_max_runtime
  attempt=$((attempt + 1))

  size="$(current_size)"
  if [[ "$size" == "$target" ]]; then
    log "Instance is already ${OCPUS} OCPU / ${MEMORY_GB} GB. Done."
    touch "$SCRIPT_DIR/.resize-done"
    exit 0
  fi

  log "Attempt #$attempt (current size: ${size:-unknown})"
  out="$(oci compute instance update \
    --instance-id "$INSTANCE_ID" \
    --shape-config "{\"ocpus\":${OCPUS},\"memoryInGBs\":${MEMORY_GB}}" \
    --force 2>&1)"
  rc=$?

  if (( rc == 0 )); then
    log "SUCCESS: resize accepted; the instance will reboot."
    notify "OCI A1 '$DISPLAY_NAME' resized to ${OCPUS} OCPU / ${MEMORY_GB} GB (rebooting)"
    touch "$SCRIPT_DIR/.resize-done"
    exit 0
  fi

  if printf '%s\n' "$out" | grep -qiE 'Out of host capacity|InternalError|"status":[[:space:]]*500|status 500'; then
    log "No capacity yet."
  elif printf '%s\n' "$out" | grep -qiE 'TooManyRequests|"status":[[:space:]]*429|status 429'; then
    log "Rate limited (429). Sleeping extra 120s..."
    sleep 120
  elif printf '%s\n' "$out" | grep -qiE 'Conflict|"status":[[:space:]]*409|IncorrectState|timed out|Connection|RequestException|status 50[234]|"status":[[:space:]]*50[234]'; then
    log "Temporary error, will retry: $out"
  else
    log "FATAL ERROR (exit $rc):"; log "$out"
    notify "OCI A1 resize stopped with error: $out"
    exit 1
  fi

  check_max_runtime
  sleep_time=$((RETRY_SECONDS + RANDOM % 16))
  log "Sleeping ${sleep_time}s..."
  sleep "$sleep_time"
done
