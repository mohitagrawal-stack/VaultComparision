#!/usr/bin/env bash
set -euo pipefail

# Read-only Vault DX adapter. The two Vault session IDs are supplied on stdin,
# never in command arguments or files. The four arguments are non-secret.
source_url="$1"
target_url="$2"
source_dir="$3"
target_dir="$4"
read -r source_session
read -r target_session

vault_bin="${VAULT_DX_BIN:-vault}"
vault_home="${VAULT_DX_HOME:-}"
source_dns="${source_url#https://}"
target_dns="${target_url#https://}"
phase_file="${VAULT_PARITY_PHASE_FILE:-}"
source_name="${VAULT_PARITY_SOURCE_NAME:-source}"
target_name="${VAULT_PARITY_TARGET_NAME:-target}"
source_user="${VAULT_DX_SOURCE_USER:-vault-parity-source}"
target_user="${VAULT_DX_TARGET_USER:-vault-parity-target}"

# Vault DX uses a persisted login for `config pull`; a shell-scoped login
# cannot be retained across these separate non-interactive CLI commands. Keep
# the required global-scoped session in the job's private HOME instead of the
# host user's normal ~/.vault directory. The backend removes this workspace at
# the end of the comparison, including on a reported DX failure.
if [[ -n "$vault_home" ]]; then
  mkdir -p "$vault_home"
  export HOME="$vault_home"
fi

set_phase() {
  [[ -n "$phase_file" ]] || return 0
  printf '%s\n' "$1" > "$phase_file"
  printf '%s\t%s\n' "$(date -u '+%a %b %d %H:%M:%S %Y')" "$1" >> "${phase_file}-events"
}

pull_configuration() {
  local dns="$1"
  local session="$2"
  local output_dir="$3"
  local username="$4"
  export VAULT_CLI_USER="$username"
  printf '%s\n' "$session" | "$vault_bin" login --dns "$dns" --session-id --scope global --yes
  "$vault_bin" config pull --dir "$output_dir"
  "$vault_bin" logout --all || true
}

set_phase "Authenticating with $source_name."
set_phase "Pulling read-only configuration from $source_name."
pull_configuration "$source_dns" "$source_session" "$source_dir" "$source_user"
set_phase "$source_name pull completed; authenticating with $target_name."
set_phase "Pulling read-only configuration from $target_name."
pull_configuration "$target_dns" "$target_session" "$target_dir" "$target_user"
set_phase "Both Vault pulls completed; returning DX exports for comparison."
