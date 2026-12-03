#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
  login)
    test "${5:-}" = --scope
    test "${6:-}" = global
    test "${7:-}" = --yes
    test -n "${VAULT_CLI_USER:-}"
    if [[ -n "${FAKE_DX_AUDIT:-}" ]]; then
      printf 'login|%s|%s\n' "$VAULT_CLI_USER" "$HOME" >> "$FAKE_DX_AUDIT"
    fi
    if [[ "${FAKE_DX_FAILURE:-}" == "login" ]]; then
      printf 'Vault API authentication failed for test account\n' >&2
      exit 23
    fi
    exit 0
    ;;
  logout) exit 0 ;;
  config)
    test "${2:-}" = pull
    test "${3:-}" = --dir
    if [[ -n "${FAKE_DX_AUDIT:-}" ]]; then
      printf 'pull|%s|%s\n' "${VAULT_CLI_USER:-}" "$HOME" >> "$FAKE_DX_AUDIT"
    fi
    if [[ "${FAKE_DX_FAILURE:-}" == "pull" ]]; then
      printf 'Vault Component Read permission is missing\n' >&2
      exit 24
    fi
    destination="$4"
    mkdir -p "$destination/components"
    if [[ "$destination" == */source ]]; then
      printf 'SIT configuration\n' > "$destination/components/object.mdl"
    else
      printf 'UAT configuration\n' > "$destination/components/object.mdl"
    fi
    ;;
  *) exit 2 ;;
esac
