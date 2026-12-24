#!/usr/bin/env bash
# Host-side entry point for every containerised task: run a command in the
# sysinit-iso workspace container with the host mounts and SSH key it needs.
#
# Usage: container-run.sh [--host] [--pubkey] [--agent] [command...]
#   --host    run on the host (test VMs use the desktop display directly)
#   --pubkey  export SSH_PUBKEY from $SSH_KEY or 1Password item $SSH_KEY_OP_ITEM
#   --agent   load $SSH_KEY_OP_ITEM's private key into a throwaway ssh-agent
#             that is forwarded into the container and killed on exit
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

want_pubkey=0
want_agent=0
run_host=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) run_host=1 ;;
    --pubkey) want_pubkey=1 ;;
    --agent) want_agent=1 ;;
    *) break ;;
  esac
  shift
done

if (( want_pubkey )); then
  export_ssh_pubkey
fi
if (( want_agent )); then
  trap stop_op_ssh_agent EXIT
  trap 'exit 130' INT TERM HUP
  start_op_ssh_agent
fi
cd "$(dirname "$SCRIPT_DIR")"
if (( run_host )); then
  "$@"
else
  export_container_mounts
  docker compose run --rm sysinit-iso "$@"
fi
