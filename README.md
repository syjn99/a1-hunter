# A1 Hunter

Auto-retry script for creating an OCI Ampere A1 free tier instance. Oracle's Always Free A1 Flex instances are perpetually out of capacity — this script keeps trying until one becomes available.

## The Problem

OCI's Always Free tier offers up to 4 OCPUs / 24 GB RAM on Ampere A1 Flex shapes, but the `Out of host capacity` error blocks creation most of the time. The only solution is to keep retrying across Availability Domains until a slot opens up.

## What the Script Does

1. Validates prerequisites (OCI CLI, jq, networking, image)
2. Resolves your VCN, public subnet, and latest Ubuntu 24.04 aarch64 image automatically
3. Cycles through all Availability Domains on each attempt
4. Retries on capacity errors, stops immediately on auth/config/limit errors
5. On success: prints the instance OCID, public IP, and optionally sends a webhook notification

## Prerequisites

- **OCI CLI** installed and configured (`oci setup config`)
- **jq** installed (`brew install jq` / `apt install jq`)
- A VCN named `vcn-openclaw` with a public subnet in your root compartment

## Usage

```bash
# Basic — generates an SSH key pair in ./ssh-keys/
./create-oci-instance.sh

# With an existing SSH key
./create-oci-instance.sh --ssh-key ~/.ssh/id_rsa.pub

# With Slack webhook notification on success
./create-oci-instance.sh --ssh-key ~/.ssh/id_rsa.pub --webhook https://hooks.slack.com/services/T.../B.../xxx

# With Telegram bot notification on success
./create-oci-instance.sh --telegram-token "123456:ABC-DEF..." --telegram-chat "987654321"

# Faster retry interval (30s instead of default 60s)
./create-oci-instance.sh --interval 30

# Custom instance name
./create-oci-instance.sh --display-name my-arm-box
```

## Options

| Flag | Description | Default |
|------|-------------|---------|
| `--ssh-key <path>` | Path to SSH public key file | Generates `./ssh-keys/oci_a1_instance` |
| `--webhook <url>` | Webhook URL to POST on success | — |
| `--telegram-token <token>` | Telegram bot token (from @BotFather) | — |
| `--telegram-chat <id>` | Telegram chat ID to notify | — |
| `--interval <sec>` | Seconds between retries | `60` |
| `--display-name <name>` | Instance display name | `a1-free-instance` |
| `--vcn-name <name>` | VCN display name to use | `vcn-openclaw` |
| `-h`, `--help` | Show help | — |

## Instance Specs

| Resource | Value |
|----------|-------|
| Shape | VM.Standard.A1.Flex |
| OCPUs | 4 |
| Memory | 24 GB |
| Image | Canonical Ubuntu 24.04 (aarch64) |
| Boot Volume | ~46.6 GB (default) |
| Public IP | Yes (auto-assigned) |

## Error Handling

| Error | Behavior |
|-------|----------|
| Out of host capacity / 500 | Retry (this is expected) |
| Rate limited (429) | Retry |
| LimitExceeded | Stop — you may already have an A1 instance |
| Auth failure (401/403) | Stop — check OCI CLI config |
| Invalid parameter (400) | Stop — check script configuration |
| Unknown error | Retry (may be transient) |

Press **Ctrl+C** at any time to stop. The script prints a summary of total attempts and elapsed time on exit.

## Telegram Setup

1. Message [@BotFather](https://t.me/BotFather) on Telegram and send `/newbot` to create a bot. Copy the **bot token**.
2. Start a chat with your new bot (or add it to a group).
3. Get your **chat ID** by messaging [@userinfobot](https://t.me/userinfobot), or for a group chat, use the Telegram Bot API:
   ```bash
   curl -s "https://api.telegram.org/bot<YOUR_BOT_TOKEN>/getUpdates" | jq '.result[0].message.chat.id'
   ```
4. Pass both values to the script:
   ```bash
   ./create-oci-instance.sh --telegram-token "123456:ABC-DEF..." --telegram-chat "987654321"
   ```

The notification is sent with Markdown formatting and includes the instance OCID, public IP, attempt count, and elapsed time.

## Running with tmux

The script can run for hours. Use `tmux` so it survives terminal disconnects.

```bash
# Start a new tmux session
tmux new -s a1-hunter

# Run the script inside tmux
./create-oci-instance.sh --ssh-key ~/.ssh/id_ed25519.pub \
  --telegram-token "YOUR_TOKEN" --telegram-chat "YOUR_CHAT_ID"

# Detach from tmux (script keeps running): press Ctrl+B, then D

# Re-attach later to check progress
tmux attach -t a1-hunter

# List all tmux sessions
tmux ls

# Kill the session when done
tmux kill-session -t a1-hunter
```

Install tmux if you don't have it:
```bash
# macOS
brew install tmux

# Ubuntu/Debian
sudo apt install tmux
```

## Tips

- Capacity tends to free up during off-peak hours (late night / early morning in your region).
- The script uses the OCI CLI `--wait-for-state RUNNING` flag, so it won't report success until the instance is actually up.
- With `--telegram-token` and `--telegram-chat` set, you'll get notified on success, fatal errors, and Ctrl+C — no need to keep watching the terminal.
