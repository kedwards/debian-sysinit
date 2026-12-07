#!/usr/bin/env bash
# Host-side entry point for every containerised task: run a command in the
# sysinit-iso workspace container with the host mounts and SSH key it needs.
#
# Usage: container-run.sh [--pubkey] [--agent] [command...]
#   --pubkey  export SSH_PUBKEY from 1Password item $SSH_KEY_OP_ITEM
#   --agent   load $SSH_KEY_OP_ITEM's private key into a throwaway ssh-agent
#             that is forwarded into the container and killed on exit
#   --root    run as root in the privileged sysinit-live service (live-build)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

want_pubkey=0
want_agent=0
service=sysinit-iso
while [[ $# -gt 0 ]]; do
  case "$1" in
    --pubkey) want_pubkey=1 ;;
    --agent) want_agent=1 ;;
    --root) service=sysinit-live ;;
    *) break ;;
  esac
  shift
done

if (( want_pubkey )); then
  export_op_ssh_pubkey
fi
if (( want_agent )); then
  trap stop_op_ssh_agent EXIT
  trap 'exit 130' INT TERM HUP
  start_op_ssh_agent
fi
export_container_mounts

cd "$(dirname "$SCRIPT_DIR")"
docker compose run --rm "$service" "$@"
