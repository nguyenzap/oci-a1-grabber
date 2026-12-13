#!/usr/bin/env bash
set -uo pipefail

# Ensure common OCI CLI install locations are in PATH
export PATH="$HOME/bin:$HOME/.local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/config.env"

if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck source=/dev/null
  source "$CONFIG_FILE"
fi

# Defaults
DISPLAY_NAME="${DISPLAY_NAME:-oracle-free-a1}"
OCPUS="${OCPUS:-2}"
MEMORY_GB="${MEMORY_GB:-12}"
BOOT_GB="${BOOT_GB:-50}"
AVAILABILITY_DOMAINS="${AVAILABILITY_DOMAINS:-}"
IMAGE_ID="${IMAGE_ID:-}"
RETRY_SECONDS="${RETRY_SECONDS:-60}"
MAX_RUNTIME_SECONDS="${MAX_RUNTIME_SECONDS:-0}"
NTFY_TOPIC="${NTFY_TOPIC:-}"
LOG_FILE="${LOG_FILE:-$SCRIPT_DIR/create-instance.log}"

mkdir -p "$(dirname "$LOG_FILE")"

log() {
  local ts
  ts="$(date '+%Y-%m-%d %H:%M:%S')"
  printf '[%s] %s\n' "$ts" "$*" | tee -a "$LOG_FILE"
}

notify() {
  local msg="$1"
  if [[ -n "$NTFY_TOPIC" ]]; then
    curl -s -o /dev/null -d "$msg" "https://ntfy.sh/$NTFY_TOPIC" || true
  fi
}

check_max_runtime() {
  if (( MAX_RUNTIME_SECONDS > 0 && SECONDS >= MAX_RUNTIME_SECONDS )); then
    log "Max runtime reached, exiting; next scheduled run will continue"
    exit 0
  fi
}

# Check prerequisites
if ! command -v oci >/dev/null 2>&1; then
  log "ERROR: 'oci' CLI not found in PATH. Install it and run 'oci setup config' first."
  exit 1
fi

for var_name in COMPARTMENT_ID SUBNET_ID SSH_PUBKEY_FILE; do
  if [[ -z "${!var_name:-}" ]]; then
    log "ERROR: Required variable '$var_name' is empty (set it in $CONFIG_FILE or the environment)"
    exit 1
  fi
done

# Expand leading ~ in SSH_PUBKEY_FILE if present
SSH_PUBKEY_FILE="${SSH_PUBKEY_FILE/#\~/$HOME}"
if [[ ! -r "$SSH_PUBKEY_FILE" ]]; then
  log "ERROR: SSH public key file not found or not readable: $SSH_PUBKEY_FILE"
  exit 1
fi

# Validate numeric inputs
for num_var in OCPUS MEMORY_GB BOOT_GB RETRY_SECONDS MAX_RUNTIME_SECONDS; do
  if [[ ! "${!num_var}" =~ ^[0-9]+$ ]]; then
    log "ERROR: '$num_var' must be a non-negative integer (got '${!num_var}')."
    exit 1
  fi
done

# Safety guard: Always Free A1 limits (2 OCPU / 12 GB total)
if (( OCPUS < 1 || OCPUS > 2 )); then
  log "ERROR: Refusing to start: OCPUS=$OCPUS is outside Always Free limits (1..2)."
  exit 1
fi
if (( MEMORY_GB < 1 || MEMORY_GB > 12 )); then
  log "ERROR: Refusing to start: MEMORY_GB=$MEMORY_GB is outside Always Free limits (1..12)."
  exit 1
fi
if (( BOOT_GB < 47 || BOOT_GB > 200 )); then
  log "ERROR: Refusing to start: BOOT_GB=$BOOT_GB is outside Always Free limits (47..200)."
  exit 1
fi

# Resolve availability domains
declare -a AD_LIST=()
if [[ -n "$AVAILABILITY_DOMAINS" ]]; then
  read -ra AD_LIST <<< "$AVAILABILITY_DOMAINS"
else
  log "Fetching availability domains for compartment $COMPARTMENT_ID..."
  ad_output="$(oci iam availability-domain list \
    --compartment-id "$COMPARTMENT_ID" \
    --query "data[].name" \
    --raw-output 2>&1)"
  ad_rc=$?
  if (( ad_rc != 0 )); then
    log "ERROR: Failed to list availability domains:"
    log "$ad_output"
    exit 1
  fi
  mapfile -t AD_LIST < <(printf '%s\n' "$ad_output" | grep -o '"[^"]*"' | tr -d '"')
fi

if (( ${#AD_LIST[@]} == 0 )); then
  log "ERROR: No availability domains found."
  exit 1
fi

# Auto-detect newest Canonical Ubuntu 24.04 aarch64 image if IMAGE_ID is empty
if [[ -z "$IMAGE_ID" ]]; then
  if ! command -v python3 >/dev/null 2>&1; then
    log "ERROR: 'python3' not found in PATH (required to auto-detect IMAGE_ID)."
    exit 1
  fi
  log "IMAGE_ID is empty; looking up newest Canonical Ubuntu 24.04 aarch64 image..."
  img_output="$(oci compute image list \
    --compartment-id "$COMPARTMENT_ID" \
    --operating-system 'Canonical Ubuntu' \
    --operating-system-version '24.04' \
    --shape VM.Standard.A1.Flex \
    --sort-by TIMECREATED \
    --sort-order DESC \
    --all \
    --query 'data[].{id:id,name:"display-name"}' \
    --output json 2>&1)"
  img_rc=$?
  if (( img_rc != 0 )); then
    log "ERROR: Failed to list Ubuntu 24.04 aarch64 images:"
    log "$img_output"
    exit 1
  fi
  parsed_img="$(printf '%s\n' "$img_output" | python3 -c '
import json, sys
try:
    items = json.load(sys.stdin)
except Exception as e:
    print(f"JSON parse error: {e}", file=sys.stderr)
    sys.exit(1)
if not isinstance(items, list):
    print("Unexpected JSON structure (expected list)", file=sys.stderr)
    sys.exit(1)
aarch64 = [i for i in items if isinstance(i, dict) and "aarch64" in (i.get("name") or "") and i.get("id")]
non_minimal = [i for i in aarch64 if "Minimal" not in i["name"]]
chosen = non_minimal[0] if non_minimal else (aarch64[0] if aarch64 else None)
if not chosen:
    print("No matching aarch64 image found", file=sys.stderr)
    sys.exit(1)
print(chosen["id"])
print(chosen["name"])
' 2>&1)"
  parse_rc=$?
  if (( parse_rc != 0 )); then
    log "ERROR: Could not find a matching Canonical Ubuntu 24.04 aarch64 image:"
    log "$parsed_img"
    log "$img_output"
    exit 1
  fi
  mapfile -t img_lines <<< "$parsed_img"
  IMAGE_ID="${img_lines[0]:-}"
  IMAGE_NAME="${img_lines[1]:-}"
  if [[ -z "$IMAGE_ID" ]]; then
    log "ERROR: Auto-detected IMAGE_ID is empty:"
    log "$img_output"
    exit 1
  fi
  log "Auto-detected image: $IMAGE_NAME ($IMAGE_ID)"
fi

log "Starting A1 instance grabber for '$DISPLAY_NAME' (${OCPUS} OCPU, ${MEMORY_GB} GB RAM, ${BOOT_GB} GB boot)."
log "Availability domains: ${AD_LIST[*]}"

attempt=0

while true; do
  check_max_runtime
  attempt=$((attempt + 1))

  # Check for an existing non-terminated instance with the same display name
  existing_out="$(oci compute instance list \
    --compartment-id "$COMPARTMENT_ID" \
    --display-name "$DISPLAY_NAME" \
    --all \
    --query "data[?\"lifecycle-state\"!='TERMINATED' && \"lifecycle-state\"!='TERMINATING'].id" \
    --raw-output 2>&1)"
  existing_rc=$?

  if (( existing_rc != 0 )); then
    if printf '%s\n' "$existing_out" | grep -qE 'NotAuthenticated|NotAuthorizedOrNotFound|InvalidParameter'; then
      log "ERROR: Fatal error checking existing instances:"
      log "$existing_out"
      notify "OCI A1 grabber failed (auth/config error): $existing_out"
      exit 1
    fi
    log "WARNING: Could not check existing instances (will retry launch): $existing_out"
  else
    existing_id="$(printf '%s\n' "$existing_out" | grep -Eo 'ocid1\.instance\.[^[:space:]"]+' | head -n1 || true)"
    if [[ -n "$existing_id" ]]; then
      log "Instance '$DISPLAY_NAME' already exists ($existing_id). Exiting to avoid duplicates."
      notify "OCI A1 instance '$DISPLAY_NAME' already exists: $existing_id"
      touch "$SCRIPT_DIR/.instance-ready"
      exit 0
    fi
  fi

  log "Attempt #$attempt: trying ${#AD_LIST[@]} availability domain(s)..."

  for ad in "${AD_LIST[@]}"; do
    log "Trying AD: $ad"
    launch_out="$(oci compute instance launch \
      --availability-domain "$ad" \
      --compartment-id "$COMPARTMENT_ID" \
      --shape "VM.Standard.A1.Flex" \
      --shape-config "{\"ocpus\":${OCPUS},\"memoryInGBs\":${MEMORY_GB}}" \
      --subnet-id "$SUBNET_ID" \
      --image-id "$IMAGE_ID" \
      --assign-public-ip true \
      --ssh-authorized-keys-file "$SSH_PUBKEY_FILE" \
      --display-name "$DISPLAY_NAME" \
      --boot-volume-size-in-gbs "$BOOT_GB" \
      --query "data.id" \
      --raw-output 2>&1)"
    launch_rc=$?

    if (( launch_rc == 0 )); then
      instance_id="$(printf '%s\n' "$launch_out" | grep -Eo 'ocid1\.instance\.[^[:space:]"]+' | head -n1 || true)"
      if [[ -z "$instance_id" ]]; then
        instance_id="$launch_out"
      fi
      log "SUCCESS! Created instance '$DISPLAY_NAME' in $ad: $instance_id"
      notify "OCI A1 instance created in $ad: $instance_id"
      touch "$SCRIPT_DIR/.instance-ready"
      exit 0
    fi

    if printf '%s\n' "$launch_out" | grep -qiE 'Out of host capacity|InternalError|"status":[[:space:]]*500|status 500'; then
      log "No capacity in $ad."
      continue
    fi

    if printf '%s\n' "$launch_out" | grep -qiE 'TooManyRequests|"status":[[:space:]]*429|status 429'; then
      check_max_runtime
      log "Rate limited (429 TooManyRequests) in $ad. Sleeping extra 120s..."
      sleep 120
      continue
    fi

    if printf '%s\n' "$launch_out" | grep -qiE 'timed out|Connection|RequestException|status 50[234]|"status":[[:space:]]*50[234]'; then
      log "Network/temporary error in $ad, will retry: $launch_out"
      continue
    fi

    # LimitExceeded, NotAuthenticated, NotAuthorizedOrNotFound, InvalidParameter, or any unknown error
    log "FATAL ERROR in $ad (exit $launch_rc):"
    log "$launch_out"
    notify "OCI A1 grabber stopped with error in $ad: $launch_out"
    exit 1
  done

  check_max_runtime
  jitter=$((RANDOM % 16))
  sleep_time=$((RETRY_SECONDS + jitter))
  log "All ADs out of capacity. Sleeping ${sleep_time}s (${RETRY_SECONDS}s + ${jitter}s jitter)..."
  sleep "$sleep_time"
done
