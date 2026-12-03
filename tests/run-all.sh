#!/usr/bin/env bash
set -euo pipefail

# Local release-readiness capture. This intentionally uses mocked browser and
# DX inputs only; it never contacts a real Vault tenant or exposes credentials.
base_url="${1:-http://127.0.0.1:8080}"

curl --connect-timeout 2 --max-time 5 -fsS "$base_url/api/health" >/dev/null || {
  echo "Vault Parity server is not reachable at $base_url. Start server.pl before running this suite." >&2
  exit 1
}

perl -c server.pl
bash -n tools/vault-parity-watchdog.sh
perl tests/normalized-diff.test.pl
bash tests/workbook-export.test.sh
bash tests/dx-runner.test.sh
bash tests/backend-smoke.sh "$base_url"
bash tests/validation.sh "$base_url"
bash tests/ui-contract.sh "$base_url"
echo 'Run readiness capture passed'
