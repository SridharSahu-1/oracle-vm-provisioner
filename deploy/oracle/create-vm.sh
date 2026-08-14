#!/usr/bin/env bash
#
# Provision the career-autopilot VM on Oracle Cloud (VM.Standard.A1.Flex, ARM).
# Loops across availability domains, retrying ONLY on "Out of host capacity"
# (the A1 free-tier pain point) until an instance provisions — while failing
# fast on real auth/limit errors so a bad key never spins forever.
#
# Auth + all inputs come from deploy/oracle/oci.env (gitignored). Never put
# secrets in this file or in chat.
#
# Usage:
#   cp deploy/oracle/oci.env.example deploy/oracle/oci.env   # then fill it in
#   ./deploy/oracle/create-vm.sh
#
# Requires: oci CLI + jq (both already present on this machine).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${OCI_ENV_FILE:-$SCRIPT_DIR/oci.env}"

# ---------- pretty logging ----------
c_reset=$'\033[0m'; c_blue=$'\033[34m'; c_green=$'\033[32m'; c_yellow=$'\033[33m'; c_red=$'\033[31m'
log()  { printf '%s[+]%s %s\n' "$c_blue"   "$c_reset" "$*"; }
ok()   { printf '%s[✓]%s %s\n' "$c_green"  "$c_reset" "$*"; }
warn() { printf '%s[!]%s %s\n' "$c_yellow" "$c_reset" "$*" >&2; }
die()  { printf '%s[x]%s %s\n' "$c_red"    "$c_reset" "$*" >&2; exit 1; }

# ntfy push (no-op unless NTFY_TOPIC is set). Used mainly by the GitHub Action.
notify() { [ -n "${NTFY_TOPIC:-}" ] || return 0; curl -fsS -m 10 -d "$1" "https://ntfy.sh/${NTFY_TOPIC}" >/dev/null 2>&1 || true; }
# When run inside GitHub Actions, hand the result to the workflow (for self-disable).
emit_created() {
  [ -n "${GITHUB_OUTPUT:-}" ] || return 0
  { printf 'created=true\n'; printf 'public_ip=%s\n' "${1:-}"; printf 'instance_id=%s\n' "${2:-}"; } >> "$GITHUB_OUTPUT"
}

# ---------- deps ----------
command -v oci >/dev/null || die "oci CLI not found. Install: brew install oci-cli"
command -v jq  >/dev/null || die "jq not found. Install: brew install jq"
[ -f "$ENV_FILE" ] || die "Config not found: $ENV_FILE  (copy oci.env.example → oci.env and fill it)"

# ---------- load config ----------
set -a; . "$ENV_FILE"; set +a

expand_tilde() { printf '%s' "${1/#\~/$HOME}"; }

require() { [ -n "${!1:-}" ] || die "Missing required value in $ENV_FILE: $1"; }
for v in OCI_TENANCY_OCID OCI_USER_OCID OCI_FINGERPRINT OCI_KEY_FILE OCI_REGION SSH_PUBLIC_KEY_FILE; do require "$v"; done

OCI_KEY_FILE="$(expand_tilde "$OCI_KEY_FILE")"
SSH_PUBLIC_KEY_FILE="$(expand_tilde "$SSH_PUBLIC_KEY_FILE")"
[ -f "$OCI_KEY_FILE" ] || die "OCI_KEY_FILE does not exist: $OCI_KEY_FILE"
[ -f "$SSH_PUBLIC_KEY_FILE" ] || die "SSH_PUBLIC_KEY_FILE does not exist: $SSH_PUBLIC_KEY_FILE"

COMPARTMENT_ID="${OCI_COMPARTMENT_OCID:-$OCI_TENANCY_OCID}"
DISPLAY_NAME="${DISPLAY_NAME:-career-autopilot}"
OCPUS="${OCPUS:-2}"                 # PAYG accounts can use 4
MEMORY_GB="${MEMORY_GB:-12}"        # PAYG accounts can use 24
BOOT_GB="${BOOT_GB:-100}"
OS_NAME="${OS_NAME:-Canonical Ubuntu}"
OS_VERSION="${OS_VERSION:-22.04}"
SHAPE="VM.Standard.A1.Flex"
RETRY_SLEEP_SECONDS="${RETRY_SLEEP_SECONDS:-60}"
MAX_ATTEMPTS="${MAX_ATTEMPTS:-0}"           # 0 = retry forever until success
MAX_RUNTIME_SECONDS="${MAX_RUNTIME_SECONDS:-0}"  # 0 = no budget; >0 = hand off to a fresh run (CI self-chaining)
START_TS="$(date +%s)"
VCN_NAME="${VCN_NAME:-${DISPLAY_NAME}-vcn}"
SUBNET_NAME="${SUBNET_NAME:-${DISPLAY_NAME}-subnet}"

# ---------- build an isolated OCI config from the env (single source of truth) ----------
chmod 600 "$OCI_KEY_FILE" 2>/dev/null || true   # oci refuses group/world-readable keys
OCI_DIR="$SCRIPT_DIR/.oci"; mkdir -p "$OCI_DIR"; chmod 700 "$OCI_DIR"
CFG="$OCI_DIR/config"
{
  printf '[DEFAULT]\n'
  printf 'user=%s\n'        "$OCI_USER_OCID"
  printf 'fingerprint=%s\n' "$OCI_FINGERPRINT"
  printf 'key_file=%s\n'    "$OCI_KEY_FILE"
  printf 'tenancy=%s\n'     "$OCI_TENANCY_OCID"
  printf 'region=%s\n'      "$OCI_REGION"
} > "$CFG"
chmod 600 "$CFG"
export OCI_CLI_CONFIG_FILE="$CFG"

oci() { command oci --config-file "$CFG" "$@"; }   # every call uses our config

# ---------- verify auth up front (fail fast, not in the retry loop) ----------
log "Verifying credentials against region $OCI_REGION ..."
oci iam region list >/dev/null 2>&1 || die "Auth check failed. Verify OCI_USER_OCID / OCI_TENANCY_OCID / OCI_FINGERPRINT / OCI_KEY_FILE in $ENV_FILE."
ok "Credentials valid."

# ---------- don't create a duplicate if one already exists ----------
EXISTING=$(oci compute instance list --compartment-id "$COMPARTMENT_ID" \
  --display-name "$DISPLAY_NAME" --lifecycle-state RUNNING \
  --query 'data[0].id' --raw-output 2>/dev/null || true)
if [ -n "$EXISTING" ] && [ "$EXISTING" != "null" ]; then
  IP=$(oci compute instance list-vnics --instance-id "$EXISTING" --query 'data[0]."public-ip"' --raw-output 2>/dev/null || true)
  ok "Instance '$DISPLAY_NAME' already RUNNING: $EXISTING  (public IP: ${IP:-unknown})"
  emit_created "${IP:-}" "$EXISTING"   # tells the Action to stop the cron
  exit 0
fi

# ---------- resolve availability domains ----------
log "Listing availability domains ..."
ADS=()   # while-read (not mapfile) so this works on macOS's stock bash 3.2
while IFS= read -r _ad; do [ -n "$_ad" ] && ADS+=("$_ad"); done \
  < <(oci iam availability-domain list --compartment-id "$COMPARTMENT_ID" --query 'data[].name' --raw-output | jq -r '.[]')
[ "${#ADS[@]}" -gt 0 ] || die "No availability domains returned — check compartment / region."
ok "Availability domains: ${ADS[*]}"

# ---------- resolve latest OS image compatible with the shape ----------
log "Finding latest '$OS_NAME $OS_VERSION' aarch64 image for $SHAPE ..."
IMAGE_ID=$(oci compute image list --compartment-id "$COMPARTMENT_ID" \
  --operating-system "$OS_NAME" --operating-system-version "$OS_VERSION" \
  --shape "$SHAPE" --sort-by TIMECREATED --sort-order DESC \
  --query 'data[0].id' --raw-output 2>/dev/null || true)
[ -n "$IMAGE_ID" ] && [ "$IMAGE_ID" != "null" ] || die "No image found for '$OS_NAME $OS_VERSION' on $SHAPE. Try a different OS_VERSION."
ok "Image: $IMAGE_ID"

# ---------- ensure networking (idempotent) ----------
VCN_ID=$(oci network vcn list --compartment-id "$COMPARTMENT_ID" --display-name "$VCN_NAME" --query 'data[0].id' --raw-output 2>/dev/null || true)
if [ -z "$VCN_ID" ] || [ "$VCN_ID" = "null" ]; then
  log "Creating VCN $VCN_NAME ..."
  VCN_ID=$(oci network vcn create --compartment-id "$COMPARTMENT_ID" --cidr-blocks '["10.0.0.0/16"]' \
    --display-name "$VCN_NAME" --wait-for-state AVAILABLE --query 'data.id' --raw-output)
  IG_ID=$(oci network internet-gateway create --compartment-id "$COMPARTMENT_ID" --vcn-id "$VCN_ID" \
    --is-enabled true --display-name "${VCN_NAME}-ig" --wait-for-state AVAILABLE --query 'data.id' --raw-output)
  RT_ID=$(oci network vcn get --vcn-id "$VCN_ID" --query 'data."default-route-table-id"' --raw-output)
  oci network route-table update --rt-id "$RT_ID" --force \
    --route-rules "[{\"destination\":\"0.0.0.0/0\",\"destinationType\":\"CIDR_BLOCK\",\"networkEntityId\":\"$IG_ID\"}]" >/dev/null
  ok "VCN + internet gateway + default route ready."
else
  ok "Reusing VCN: $VCN_ID"
fi

SUBNET_ID="${SUBNET_ID:-}"
if [ -z "$SUBNET_ID" ] || [ "$SUBNET_ID" = "null" ]; then
  SUBNET_ID=$(oci network subnet list --compartment-id "$COMPARTMENT_ID" --vcn-id "$VCN_ID" \
    --display-name "$SUBNET_NAME" --query 'data[0].id' --raw-output 2>/dev/null || true)
fi
if [ -z "$SUBNET_ID" ] || [ "$SUBNET_ID" = "null" ]; then
  log "Creating public subnet $SUBNET_NAME ..."
  SUBNET_ID=$(oci network subnet create --compartment-id "$COMPARTMENT_ID" --vcn-id "$VCN_ID" \
    --cidr-block 10.0.1.0/24 --display-name "$SUBNET_NAME" \
    --wait-for-state AVAILABLE --query 'data.id' --raw-output)
fi
ok "Subnet: $SUBNET_ID  (default security list already permits inbound SSH:22)"

# ---------- launch args ----------
SHAPE_CONFIG=$(printf '{"ocpus": %s, "memoryInGBs": %s}' "$OCPUS" "$MEMORY_GB")
METADATA=$(jq -n --arg k "$(cat "$SSH_PUBLIC_KEY_FILE")" '{ssh_authorized_keys:$k}')

CLOUD_INIT_ARGS=()
CLOUD_INIT_FILE="$(expand_tilde "${CLOUD_INIT_FILE:-$SCRIPT_DIR/cloud-init.yaml}")"
if [ "${CLOUD_INIT_FILE}" != "none" ] && [ -f "$CLOUD_INIT_FILE" ]; then
  CLOUD_INIT_ARGS=(--user-data-file "$CLOUD_INIT_FILE")
  log "Cloud-init: $CLOUD_INIT_FILE (installs docker + git on first boot)"
fi

launch_once() {  # $1 = availability domain; echoes launch JSON on success
  local ad="$1" out rc
  set +e
  out=$(oci compute instance launch \
    --compartment-id "$COMPARTMENT_ID" \
    --availability-domain "$ad" \
    --shape "$SHAPE" \
    --shape-config "$SHAPE_CONFIG" \
    --image-id "$IMAGE_ID" \
    --subnet-id "$SUBNET_ID" \
    --assign-public-ip true \
    --display-name "$DISPLAY_NAME" \
    --boot-volume-size-in-gbs "$BOOT_GB" \
    --metadata "$METADATA" \
    "${CLOUD_INIT_ARGS[@]}" \
    --wait-for-state RUNNING --max-wait-seconds 900 --wait-interval-seconds 15 2>&1)
  rc=$?
  set -e
  if [ $rc -eq 0 ]; then printf '%s' "$out"; return 0; fi
  # Retry only on genuine capacity / transient service errors:
  if printf '%s' "$out" | grep -qiE 'Out of host capacity|OutOfHostCapacity|InternalError|Service.?Unavailable|Too.?Many.?Requests|429|500|503'; then
    return 10
  fi
  printf '%s\n' "$out" >&2   # anything else (auth, LimitExceeded, quota) is fatal
  return 1
}

# ---------- retry loop ----------
log "Launching $SHAPE ($OCPUS OCPU / ${MEMORY_GB}GB, ${BOOT_GB}GB boot) as '$DISPLAY_NAME'"
warn "On Always Free the ceiling is 2 OCPU / 12 GB. 4/24 needs a Pay-As-You-Go tenancy (also fixes capacity)."
attempt=0
while :; do
  for AD in "${ADS[@]}"; do
    attempt=$((attempt+1))
    log "Attempt #$attempt — availability domain: $AD"
    if RESULT=$(launch_once "$AD"); then
      INSTANCE_ID=$(printf '%s' "$RESULT" | jq -r '.data.id')
      IP=$(oci compute instance list-vnics --instance-id "$INSTANCE_ID" --query 'data[0]."public-ip"' --raw-output 2>/dev/null || true)
      ok "Instance RUNNING: $INSTANCE_ID"
      ok "Public IP: ${IP:-<none — check console>}"
      emit_created "${IP:-}" "$INSTANCE_ID"
      notify "✅ Oracle VM '$DISPLAY_NAME' created — ssh ubuntu@${IP:-unknown}"
      echo
      ok "Next: ssh ubuntu@${IP:-<ip>}   then follow deploy/ORACLE_CLOUD_SETUP.md from step 3."
      exit 0
    else
      rc=$?
      if [ $rc -eq 1 ]; then
        notify "❌ Oracle VM launch FATAL (auth/quota/limit) — check the logs, cron won't fix this."
        die "Fatal launch error (not capacity). See message above — likely auth, quota/LimitExceeded, or a bad image/subnet."
      fi
      warn "Out of capacity in $AD — trying next."
    fi
    if [ "$MAX_ATTEMPTS" -gt 0 ] && [ "$attempt" -ge "$MAX_ATTEMPTS" ]; then
      die "Reached MAX_ATTEMPTS=$MAX_ATTEMPTS without a slot. Upgrade to Pay-As-You-Go or try another region."
    fi
  done
  # CI mode: one sweep per scheduled run — exit 0 (green) so the cron retries next tick.
  if [ "${SWEEP_ONCE:-0}" = "1" ]; then
    warn "All ADs out of capacity this sweep — exiting 0 for the scheduled job to retry."
    exit 0
  fi
  # Self-chaining CI mode: exit before the job's time limit and let the workflow relaunch a fresh run.
  if [ "$MAX_RUNTIME_SECONDS" -gt 0 ] && [ "$(( $(date +%s) - START_TS + RETRY_SLEEP_SECONDS ))" -ge "$MAX_RUNTIME_SECONDS" ]; then
    warn "Runtime budget ${MAX_RUNTIME_SECONDS}s reached without a slot — handing off to a fresh run."
    [ -n "${GITHUB_OUTPUT:-}" ] && echo "budget_exhausted=true" >> "$GITHUB_OUTPUT"
    exit 0
  fi
  log "All ADs out of capacity. Sleeping ${RETRY_SLEEP_SECONDS}s before the next sweep... (Ctrl-C to stop)"
  sleep "$RETRY_SLEEP_SECONDS"
done
