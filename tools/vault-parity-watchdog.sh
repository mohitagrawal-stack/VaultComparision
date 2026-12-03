#!/usr/bin/env bash
set -euo pipefail

# Local availability watchdog for Vault Parity. It is intentionally scoped to
# this workspace and only manages the server process it starts itself.
watchdog_root=$(cd "$(dirname "$0")/.." && pwd)
watchdog_data="$watchdog_root/.vault-parity-data"
watchdog_pid_file="$watchdog_data/watchdog.pid"
server_pid_file="$watchdog_data/server.pid"
watchdog_log="$watchdog_data/watchdog.log"
server_log="$watchdog_data/server.log"
restart_request="$watchdog_data/restart-request.json"
health_url="${VAULT_PARITY_HEALTH_URL:-http://127.0.0.1:8080/api/health}"
interval_seconds="${VAULT_PARITY_WATCHDOG_INTERVAL:-180}"

mkdir -p "$watchdog_data"

if [[ -f "$watchdog_pid_file" ]] && kill -0 "$(<"$watchdog_pid_file")" 2>/dev/null; then
  echo "Vault Parity watchdog is already running." >&2
  exit 0
fi
printf '%s\n' "$$" > "$watchdog_pid_file"
trap 'rm -f "$watchdog_pid_file"' EXIT INT TERM
restart_requested=''
trap 'restart_requested=yes' USR1

record_probe() {
  local status="$1"
  local message="$2"
  printf '{"checked_at":"%s","status":"%s","message":"%s"}\n' \
    "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$status" "${message//\"/\\\"}" > "$watchdog_data/watchdog-status.json"
  printf '%s %s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$status" "$message" >> "$watchdog_log"
}

health_is_online() {
  curl --connect-timeout 3 --max-time 10 --silent --fail "$health_url" | grep -q '"status":"online"'
}

start_managed_server() {
  if [[ -f "$server_pid_file" ]] && kill -0 "$(<"$server_pid_file")" 2>/dev/null; then
    kill "$(<"$server_pid_file")" 2>/dev/null || true
  fi
  (
    cd "$watchdog_root"
    nohup perl server.pl >> "$server_log" 2>&1 &
    printf '%s\n' "$!" > "$server_pid_file"
  )
  record_probe "restarting" "Health probe failed; started managed Vault Parity server."
}

while true; do
  if [[ -n "$restart_requested" || -f "$restart_request" ]]; then
    restart_requested=''
    rm -f "$restart_request"
    start_managed_server
  elif health_is_online; then
    record_probe "online" "Health probe succeeded."
  else
    start_managed_server
  fi
  sleep "$interval_seconds"
done
