#!/usr/bin/env bash
#
# create-oci-instance.sh
#
# Automatically retries creating an OCI Ampere A1 Free Tier instance
# until capacity becomes available. Cycles through all Availability
# Domains on each attempt.
#
# Usage:
#   ./create-oci-instance.sh [OPTIONS]
#
# Options:
#   --ssh-key <path>      Path to SSH public key file (generates one if omitted)
#   --webhook <url>       Webhook URL to POST on success (e.g. Slack incoming webhook)
#   --telegram-token <t>  Telegram bot token (from @BotFather)
#   --telegram-chat <id>  Telegram chat ID to send notifications to
#   --interval <seconds>  Retry interval in seconds (default: 60)
#   --display-name <name> Instance display name (default: a1-free-instance)
#   --vcn-name <name>     VCN display name to use (default: vcn-openclaw)
#   -h, --help            Show this help message

set -euo pipefail

# ─── Defaults ────────────────────────────────────────────────────────────────

RETRY_INTERVAL=60
DISPLAY_NAME="a1-free-instance"
SSH_KEY_FILE=""
WEBHOOK_URL=""
TELEGRAM_BOT_TOKEN=""
TELEGRAM_CHAT_ID=""
SHAPE="VM.Standard.A1.Flex"
OCPUS=4
MEMORY_GB=24
VCN_NAME="vcn-openclaw"
ATTEMPT=0
START_TIME=$(date +%s)

# ─── Colors / helpers ────────────────────────────────────────────────────────

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m' # No Color

log()   { echo -e "$(date '+%Y-%m-%d %H:%M:%S') ${CYAN}[INFO]${NC}  $*"; }
warn()  { echo -e "$(date '+%Y-%m-%d %H:%M:%S') ${YELLOW}[WARN]${NC}  $*"; }
err()   { echo -e "$(date '+%Y-%m-%d %H:%M:%S') ${RED}[ERROR]${NC} $*" >&2; }
ok()    { echo -e "$(date '+%Y-%m-%d %H:%M:%S') ${GREEN}[OK]${NC}    $*"; }

elapsed() {
    local now=$(date +%s)
    local secs=$(( now - START_TIME ))
    printf '%02dh %02dm %02ds' $((secs/3600)) $(((secs%3600)/60)) $((secs%60))
}

usage() {
    sed -n '/^# Usage:/,/^$/p' "$0" | sed 's/^# \?//'
    exit 0
}

send_telegram() {
    local message="$1"
    if [[ -z "$TELEGRAM_BOT_TOKEN" || -z "$TELEGRAM_CHAT_ID" ]]; then
        return 0
    fi
    curl -s -X POST \
        "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
        -d chat_id="$TELEGRAM_CHAT_ID" \
        -d text="$message" \
        -d parse_mode="Markdown" \
        >/dev/null 2>&1 && ok "Telegram notification sent." || warn "Telegram notification failed."
}

# ─── Parse arguments ─────────────────────────────────────────────────────────

while [[ $# -gt 0 ]]; do
    case "$1" in
        --ssh-key)    SSH_KEY_FILE="$2"; shift 2 ;;
        --webhook)    WEBHOOK_URL="$2";  shift 2 ;;
        --telegram-token) TELEGRAM_BOT_TOKEN="$2"; shift 2 ;;
        --telegram-chat)  TELEGRAM_CHAT_ID="$2";   shift 2 ;;
        --interval)   RETRY_INTERVAL="$2"; shift 2 ;;
        --display-name) DISPLAY_NAME="$2"; shift 2 ;;
        --vcn-name)   VCN_NAME="$2"; shift 2 ;;
        -h|--help)    usage ;;
        *) err "Unknown option: $1"; usage ;;
    esac
done

# ─── Ctrl+C handler ─────────────────────────────────────────────────────────

cleanup() {
    echo ""
    warn "Interrupted by user."
    log "Total attempts: ${BOLD}$ATTEMPT${NC}"
    log "Elapsed time:   ${BOLD}$(elapsed)${NC}"
    send_telegram "$(printf '*A1 Hunter STOPPED*\n\nReason: Interrupted by user (Ctrl+C)\nAttempts: %d\nElapsed: %s' "$ATTEMPT" "$(elapsed)")"
    exit 130
}
trap cleanup INT TERM

# ─── Prerequisites ───────────────────────────────────────────────────────────

log "Checking prerequisites..."

if ! command -v oci &>/dev/null; then
    err "OCI CLI is not installed. Run: https://docs.oracle.com/en-us/iaas/Content/API/SDKDocs/cliinstall.htm"
    exit 1
fi

if ! command -v jq &>/dev/null; then
    err "jq is not installed. Install it with your package manager (brew install jq / apt install jq)."
    exit 1
fi

# Validate Telegram settings (need both or neither)
if [[ -n "$TELEGRAM_BOT_TOKEN" && -z "$TELEGRAM_CHAT_ID" ]]; then
    err "--telegram-token requires --telegram-chat to be set as well."
    exit 1
fi
if [[ -z "$TELEGRAM_BOT_TOKEN" && -n "$TELEGRAM_CHAT_ID" ]]; then
    err "--telegram-chat requires --telegram-token to be set as well."
    exit 1
fi

# Read tenancy OCID from config
TENANCY_OCID=$(grep -m1 '^tenancy' ~/.oci/config 2>/dev/null | cut -d= -f2 | tr -d ' ') || true
if [[ -z "$TENANCY_OCID" ]]; then
    err "Cannot determine tenancy OCID. Is OCI CLI configured? Run: oci setup config"
    exit 1
fi
ok "Tenancy OCID: $TENANCY_OCID"

COMPARTMENT_OCID="$TENANCY_OCID"  # Root compartment

# Verify OCI CLI authentication actually works
log "Verifying OCI CLI authentication..."
AUTH_CHECK=$(oci iam region list --output json 2>&1) || true
if echo "$AUTH_CHECK" | grep -qi "NotAuthenticated\|NotAuthorized\|401\|403"; then
    err "OCI CLI authentication failed. Check your API key and config."
    err "Output: $(echo "$AUTH_CHECK" | head -5)"
    err "Try: oci setup config"
    exit 1
fi
ok "OCI CLI authenticated successfully"
ok "Using root compartment: $COMPARTMENT_OCID"

# ─── SSH Key ─────────────────────────────────────────────────────────────────

if [[ -n "$SSH_KEY_FILE" ]]; then
    if [[ ! -f "$SSH_KEY_FILE" ]]; then
        err "SSH public key file not found: $SSH_KEY_FILE"
        exit 1
    fi
    SSH_PUBLIC_KEY=$(cat "$SSH_KEY_FILE")
    ok "Using SSH key: $SSH_KEY_FILE"
else
    KEY_DIR="$(pwd)/ssh-keys"
    KEY_PATH="$KEY_DIR/oci_a1_instance"
    if [[ -f "${KEY_PATH}.pub" ]]; then
        log "Reusing existing generated key: ${KEY_PATH}.pub"
    else
        log "No SSH key provided. Generating a new key pair..."
        mkdir -p "$KEY_DIR"
        ssh-keygen -t ed25519 -f "$KEY_PATH" -N "" -C "oci-a1-free-tier"
        ok "Key pair generated:"
        log "  Private: $KEY_PATH"
        log "  Public:  ${KEY_PATH}.pub"
    fi
    SSH_KEY_FILE="${KEY_PATH}.pub"
    SSH_PUBLIC_KEY=$(cat "$SSH_KEY_FILE")
fi

# ─── Networking: find VCN and public subnet ──────────────────────────────────

log "Looking up VCN '$VCN_NAME'..."

VCN_OUTPUT=$(oci network vcn list \
    --compartment-id "$COMPARTMENT_OCID" \
    --display-name "$VCN_NAME" \
    --lifecycle-state AVAILABLE \
    --query 'data[0].id' \
    --raw-output 2>&1) && VCN_RC=0 || VCN_RC=$?

if [[ $VCN_RC -ne 0 ]]; then
    err "Failed to list VCNs:"
    err "$VCN_OUTPUT"
    exit 1
fi
VCN_OCID="$VCN_OUTPUT"

if [[ -z "$VCN_OCID" || "$VCN_OCID" == "null" || "$VCN_OCID" == "None" ]]; then
    err "VCN '$VCN_NAME' not found in compartment. Create it first in the OCI console."
    exit 1
fi
ok "VCN OCID: $VCN_OCID"

log "Looking up public subnet in VCN..."
SUBNET_OUTPUT=$(oci network subnet list \
    --compartment-id "$COMPARTMENT_OCID" \
    --vcn-id "$VCN_OCID" \
    --lifecycle-state AVAILABLE \
    --raw-output 2>&1) && SUBNET_RC=0 || SUBNET_RC=$?

if [[ $SUBNET_RC -ne 0 ]]; then
    err "Failed to list subnets:"
    err "$SUBNET_OUTPUT"
    exit 1
fi

# Prefer a public subnet, fall back to first available
SUBNET_OCID=$(echo "$SUBNET_OUTPUT" | jq -r '[.data[] | select(."prohibit-public-ip-on-vnic" == false)] | .[0].id // empty' 2>/dev/null)
if [[ -z "$SUBNET_OCID" || "$SUBNET_OCID" == "null" ]]; then
    SUBNET_OCID=$(echo "$SUBNET_OUTPUT" | jq -r '.data[0].id // empty' 2>/dev/null)
fi

if [[ -z "$SUBNET_OCID" || "$SUBNET_OCID" == "null" ]]; then
    err "No subnet found in VCN '$VCN_NAME'. Create a public subnet first."
    exit 1
fi
ok "Subnet OCID: $SUBNET_OCID"

# ─── Availability Domains ───────────────────────────────────────────────────

log "Fetching Availability Domains..."

AD_OUTPUT=$(oci iam availability-domain list \
    --compartment-id "$TENANCY_OCID" \
    --query 'data[].name' \
    --raw-output 2>&1) && AD_RC=0 || AD_RC=$?

if [[ $AD_RC -ne 0 ]]; then
    err "Failed to list Availability Domains:"
    err "$AD_OUTPUT"
    exit 1
fi

AD_LIST=$(echo "$AD_OUTPUT" | jq -r '.[]' 2>/dev/null)
if [[ -z "$AD_LIST" ]]; then
    err "No Availability Domains found."
    exit 1
fi

ADS=()
while IFS= read -r line; do
    ADS+=("$line")
done <<< "$AD_LIST"
AD_COUNT=${#ADS[@]}
ok "Found $AD_COUNT Availability Domain(s):"
for ad in "${ADS[@]}"; do
    log "  - $ad"
done

# ─── Image: latest Ubuntu 24.04 aarch64 ─────────────────────────────────────

log "Finding latest Ubuntu 24.04 aarch64 image..."

IMAGE_OUTPUT=$(oci compute image list \
    --compartment-id "$COMPARTMENT_OCID" \
    --operating-system "Canonical Ubuntu" \
    --operating-system-version "24.04" \
    --shape "$SHAPE" \
    --sort-by TIMECREATED \
    --sort-order DESC \
    --query 'data[0].id' \
    --raw-output 2>&1) && IMAGE_RC=0 || IMAGE_RC=$?

if [[ $IMAGE_RC -ne 0 ]]; then
    err "Failed to list images:"
    err "$IMAGE_OUTPUT"
    exit 1
fi
IMAGE_OCID="$IMAGE_OUTPUT"

if [[ -z "$IMAGE_OCID" || "$IMAGE_OCID" == "null" || "$IMAGE_OCID" == "None" ]]; then
    # Broader search: list all Ubuntu images and filter
    IMAGE_OUTPUT=$(oci compute image list \
        --compartment-id "$COMPARTMENT_OCID" \
        --operating-system "Canonical Ubuntu" \
        --sort-by TIMECREATED \
        --sort-order DESC \
        --all \
        --query 'data[?"operating-system-version"==`24.04`] | [0].id' \
        --raw-output 2>&1) && IMAGE_RC=0 || IMAGE_RC=$?

    if [[ $IMAGE_RC -ne 0 ]]; then
        err "Failed to list images (broad search):"
        err "$IMAGE_OUTPUT"
        exit 1
    fi
    IMAGE_OCID="$IMAGE_OUTPUT"
fi

if [[ -z "$IMAGE_OCID" || "$IMAGE_OCID" == "null" || "$IMAGE_OCID" == "None" ]]; then
    err "Could not find Ubuntu 24.04 aarch64 image. Verify it's available in your region."
    exit 1
fi
ok "Image OCID: $IMAGE_OCID"

# ─── Summary before starting ────────────────────────────────────────────────

echo ""
log "${BOLD}=== Instance Configuration ===${NC}"
log "  Shape:        $SHAPE"
log "  OCPUs:        $OCPUS"
log "  Memory:       ${MEMORY_GB} GB"
log "  Display Name: $DISPLAY_NAME"
log "  Image:        $IMAGE_OCID"
log "  Subnet:       $SUBNET_OCID"
log "  Retry every:  ${RETRY_INTERVAL}s"
if [[ -n "$WEBHOOK_URL" ]]; then
    log "  Webhook:      (configured)"
fi
if [[ -n "$TELEGRAM_BOT_TOKEN" ]]; then
    log "  Telegram:     chat $TELEGRAM_CHAT_ID (configured)"
fi
echo ""
log "${BOLD}Starting instance creation attempts...${NC}"
send_telegram "$(printf '*A1 Hunter STARTED*\n\nShape: %s (%d OCPUs, %d GB)\nADs: %d\nRetry interval: %ds' "$SHAPE" "$OCPUS" "$MEMORY_GB" "$AD_COUNT" "$RETRY_INTERVAL")"
echo ""

# ─── Retry loop ──────────────────────────────────────────────────────────────

while true; do
    AD_INDEX=$(( ATTEMPT % AD_COUNT ))
    AD_NAME="${ADS[$AD_INDEX]}"
    ATTEMPT=$(( ATTEMPT + 1 ))

    log "${BOLD}Attempt #$ATTEMPT${NC} | AD: ${CYAN}$AD_NAME${NC} | Elapsed: $(elapsed)"

    # Print copy-pasteable command for manual debugging
    echo ""
    echo "oci compute instance launch --compartment-id $COMPARTMENT_OCID --availability-domain \"$AD_NAME\" --shape $SHAPE --shape-config '{\"ocpus\": $OCPUS, \"memoryInGBs\": $MEMORY_GB}' --image-id $IMAGE_OCID --subnet-id $SUBNET_OCID --assign-public-ip true --display-name $DISPLAY_NAME --ssh-authorized-keys-file $SSH_KEY_FILE --wait-for-state RUNNING --wait-interval-seconds 15 --max-wait-seconds 600"
    echo ""

    LAUNCH_OUTPUT=$(oci compute instance launch \
        --compartment-id "$COMPARTMENT_OCID" \
        --availability-domain "$AD_NAME" \
        --shape "$SHAPE" \
        --shape-config "{\"ocpus\": $OCPUS, \"memoryInGBs\": $MEMORY_GB}" \
        --image-id "$IMAGE_OCID" \
        --subnet-id "$SUBNET_OCID" \
        --assign-public-ip true \
        --display-name "$DISPLAY_NAME" \
        --ssh-authorized-keys-file "$SSH_KEY_FILE" \
        --wait-for-state RUNNING \
        --wait-interval-seconds 15 \
        --max-wait-seconds 600 \
        2>&1) && LAUNCH_RC=0 || LAUNCH_RC=$?

    if [[ $LAUNCH_RC -eq 0 ]]; then
        # ── Success ──────────────────────────────────────────────────────
        echo ""
        ok "${BOLD}=====================================${NC}"
        ok "${BOLD}  INSTANCE CREATED SUCCESSFULLY!${NC}"
        ok "${BOLD}=====================================${NC}"
        echo ""

        INSTANCE_OCID=$(echo "$LAUNCH_OUTPUT" | jq -r '.data.id // empty' 2>/dev/null)
        if [[ -z "$INSTANCE_OCID" ]]; then
            # Try to extract from the wait output format
            INSTANCE_OCID=$(echo "$LAUNCH_OUTPUT" | jq -r '.data.id // .id // empty' 2>/dev/null || true)
        fi

        ok "Instance OCID: $INSTANCE_OCID"
        log "Total attempts: $ATTEMPT"
        log "Total time:     $(elapsed)"

        # Fetch public IP
        if [[ -n "$INSTANCE_OCID" ]]; then
            sleep 5  # Brief wait for VNIC attachment
            VNIC_ATTACHMENTS=$(oci compute vnic-attachment list \
                --compartment-id "$COMPARTMENT_OCID" \
                --instance-id "$INSTANCE_OCID" \
                --query 'data[0]."vnic-id"' \
                --raw-output 2>/dev/null) || true

            if [[ -n "$VNIC_ATTACHMENTS" && "$VNIC_ATTACHMENTS" != "null" ]]; then
                PUBLIC_IP=$(oci network vnic get \
                    --vnic-id "$VNIC_ATTACHMENTS" \
                    --query 'data."public-ip"' \
                    --raw-output 2>/dev/null) || true
                if [[ -n "$PUBLIC_IP" && "$PUBLIC_IP" != "null" ]]; then
                    ok "Public IP: $PUBLIC_IP"
                    echo ""
                    log "Connect with: ${BOLD}ssh -i <private-key> ubuntu@$PUBLIC_IP${NC}"
                fi
            fi
        fi

        # Send webhook notification
        if [[ -n "$WEBHOOK_URL" ]]; then
            log "Sending webhook notification..."
            WEBHOOK_PAYLOAD=$(jq -n \
                --arg text "OCI A1 instance created! OCID: ${INSTANCE_OCID:-unknown}, IP: ${PUBLIC_IP:-pending}, Attempts: $ATTEMPT, Time: $(elapsed)" \
                '{text: $text}')
            curl -s -X POST -H 'Content-Type: application/json' \
                -d "$WEBHOOK_PAYLOAD" \
                "$WEBHOOK_URL" >/dev/null 2>&1 && ok "Webhook sent." || warn "Webhook delivery failed."
        fi

        # Send Telegram notification
        send_telegram "$(printf '*OCI A1 Instance Created!*\n\nOCID: `%s`\nPublic IP: `%s`\nAttempts: %d\nElapsed: %s' \
            "${INSTANCE_OCID:-unknown}" "${PUBLIC_IP:-pending}" "$ATTEMPT" "$(elapsed)")"

        exit 0
    fi

    # ── Failure: classify the error ──────────────────────────────────────

    if echo "$LAUNCH_OUTPUT" | grep -qi "out of host capacity\|Out of capacity\|InternalError\|500"; then
        warn "Out of host capacity in $AD_NAME. Will retry in ${RETRY_INTERVAL}s..."
    elif echo "$LAUNCH_OUTPUT" | grep -qi "too many requests\|429\|TooManyRequests"; then
        warn "Rate limited. Will retry in ${RETRY_INTERVAL}s..."
    elif echo "$LAUNCH_OUTPUT" | grep -qi "LimitExceeded\|limit.*exceeded"; then
        err "Service limit exceeded. You may already have an A1 instance running."
        err "Output: $LAUNCH_OUTPUT"
        send_telegram "$(printf '*A1 Hunter STOPPED*\n\nReason: Service limit exceeded\nAttempts: %d\nElapsed: %s' "$ATTEMPT" "$(elapsed)")"
        exit 1
    elif echo "$LAUNCH_OUTPUT" | grep -qi "NotAuthorized\|NotAuthenticated\|401\|403"; then
        err "Authentication/authorization failure."
        err "Output: $LAUNCH_OUTPUT"
        send_telegram "$(printf '*A1 Hunter STOPPED*\n\nReason: Auth failure (401/403)\nAttempts: %d\nElapsed: %s' "$ATTEMPT" "$(elapsed)")"
        exit 1
    elif echo "$LAUNCH_OUTPUT" | grep -qi "InvalidParameter\|400"; then
        err "Invalid parameter in request."
        err "Output: $LAUNCH_OUTPUT"
        send_telegram "$(printf '*A1 Hunter STOPPED*\n\nReason: Invalid parameter (400)\nAttempts: %d\nElapsed: %s' "$ATTEMPT" "$(elapsed)")"
        exit 1
    else
        # Unknown error — log it but keep retrying (could be transient)
        warn "Unexpected error. Retrying..."
        warn "Output (truncated): $(echo "$LAUNCH_OUTPUT" | head -5)"
    fi

    # Countdown timer
    for (( i=RETRY_INTERVAL; i>0; i-- )); do
        printf "\r  Retrying in %3ds... " "$i"
        sleep 1
    done
    printf "\r                        \r"
done
