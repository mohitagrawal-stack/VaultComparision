#!/usr/bin/env bash
set -euo pipefail

workspace=$(mktemp -d)
trap 'rm -rf "$workspace"' EXIT
runner="$PWD/dx-runner.sh"
fake_dx="$PWD/tests/fake-vault-dx.sh"

# Successful pulls create isolated configuration folders for both environments.
audit="$workspace/dx-audit.log"
dx_home="$workspace/isolated-dx-home"
printf 'source-session\ntarget-session\n' | FAKE_DX_AUDIT="$audit" VAULT_DX_HOME="$dx_home" VAULT_DX_SOURCE_USER='source.integration' VAULT_DX_TARGET_USER='target.integration' VAULT_DX_BIN="$fake_dx" "$runner" \
  https://sit.example.veevavault.com https://uat.example.veevavault.com \
  "$workspace/source" "$workspace/target"
test -f "$workspace/source/components/object.mdl"
test -f "$workspace/target/components/object.mdl"
grep -Fx "login|source.integration|$dx_home" "$audit"
grep -Fx "pull|source.integration|$dx_home" "$audit"
grep -Fx "login|target.integration|$dx_home" "$audit"
grep -Fx "pull|target.integration|$dx_home" "$audit"

# A DX login error must stop the adapter and preserve the provider diagnostic
# on stderr so the backend can return a safe, useful message.
set +e
printf 'source-session\ntarget-session\n' | FAKE_DX_FAILURE=login VAULT_DX_BIN="$fake_dx" "$runner" \
  https://sit.example.veevavault.com https://uat.example.veevavault.com \
  "$workspace/failed-source" "$workspace/failed-target" >"$workspace/stdout" 2>"$workspace/stderr"
exit_code=$?
set -e
test "$exit_code" = 23
grep -q 'Vault API authentication failed for test account' "$workspace/stderr"

# A component-read failure must also stop before the target pull proceeds.
set +e
printf 'source-session\ntarget-session\n' | FAKE_DX_FAILURE=pull VAULT_DX_BIN="$fake_dx" "$runner" \
  https://sit.example.veevavault.com https://uat.example.veevavault.com \
  "$workspace/denied-source" "$workspace/denied-target" >"$workspace/stdout" 2>"$workspace/stderr"
exit_code=$?
set -e
test "$exit_code" = 24
grep -q 'Vault Component Read permission is missing' "$workspace/stderr"
test ! -d "$workspace/denied-target/components"

echo 'dx runner tests passed'
