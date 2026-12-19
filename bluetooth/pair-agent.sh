#!/usr/bin/env bash
# Headless pairing using the existing bluez-tools agent. bt-agent's foreground
# mode can ask for confirmation even with NoInputNoOutput; feed answers while
# keeping the agent supervised. --daemon rejects RequestAuthorization and forks.
set -euo pipefail

log() { printf '[pair-agent] %s\n' "$*" >&2; }
[[ $EUID -eq 0 ]] || { log 'Run as root'; exit 1; }

AGENT_PID=""
cleanup() {
  if [[ -n "$AGENT_PID" ]]; then
    kill "$AGENT_PID" 2>/dev/null || true
    wait "$AGENT_PID" 2>/dev/null || true
  fi
  bluetoothctl discoverable off >/dev/null 2>&1 || true
  bluetoothctl pairable off >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 0' TERM INT

# bluetooth.service may be ready before hciuart has registered the controller.
ready=0
for ((attempt=0; attempt<30; attempt++)); do
  bluetoothctl power on >/dev/null 2>&1 || true
  if bluetoothctl show | grep -q 'Powered: yes'; then
    ready=1
    break
  fi
  sleep 1
done
[[ $ready -eq 1 ]] || { log 'No powered Bluetooth controller; retrying via systemd'; exit 1; }

command -v bt-agent >/dev/null || { log 'Install bluez-tools'; exit 1; }
# The agent registers itself as the default agent. Paired devices receive
# service authorization on reconnection. yes exits when the agent closes stdin.
yes | bt-agent --capability=NoInputNoOutput &
AGENT_PID=$!
bluetoothctl system-alias bt2iap
bluetoothctl discoverable on
bluetoothctl pairable on
log 'Pairing open as bt2iap; waiting for phone (auto-accept enabled)'
wait "$AGENT_PID"
