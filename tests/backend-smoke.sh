#!/usr/bin/env bash
set -euo pipefail

base_url="${1:-http://127.0.0.1:8080}"
curl_cmd=(curl --connect-timeout 2 --max-time 10)
test_root=$(mktemp -d)
trap 'rm -rf "$test_root"' EXIT
printf 'source-session\ntarget-session\n' | VAULT_DX_BIN="$PWD/tests/fake-vault-dx.sh" ./dx-runner.sh \
  https://sit.example.veevavault.com https://uat.example.veevavault.com "$test_root/source" "$test_root/target"
grep -q 'SIT configuration' "$test_root/source/components/object.mdl"
grep -q 'UAT configuration' "$test_root/target/components/object.mdl"

capabilities=$("${curl_cmd[@]}" -fsS "$base_url/api/capabilities")
printf '%s' "$capabilities" | grep -q '"retention_days":7'

downtime=$("${curl_cmd[@]}" -fsS "$base_url/api/downtime")
printf '%s' "$downtime" | grep -q '"report_type":"utility_downtime"'
printf '%s' "$downtime" | grep -q '"status":"not_configured"'

saved=$("${curl_cmd[@]}" -fsS "$base_url/api/saved-environments")
printf '%s' "$saved" | grep -q '"environments":'
! printf '%s' "$saved" | grep -qiE '"(password|token|session)"'

status=$("${curl_cmd[@]}" -sS -o "$test_root/activity.json" -w '%{http_code}' -X POST "$base_url/api/activity" \
  -H 'Content-Type: application/json' --data '{"actor_name":"Test User","action":"launch"}')
test "$status" = 201
grep -q '"accepted":true' "$test_root/activity.json"

status=$("${curl_cmd[@]}" -sS -o "$test_root/compare.json" -w '%{http_code}' -X POST "$base_url/api/compare" \
  -H 'Content-Type: application/json' \
  --data '{"source_connection_id":"missing","target_connection_id":"missing","source":{"name":"SIT"},"target":{"name":"UAT"},"scope":["metadata"]}')
test "$status" = 409
grep -q 'Both Vault connections must be verified again' "$test_root/compare.json"

status=$("${curl_cmd[@]}" -sS -o "$test_root/no-scope.json" -w '%{http_code}' -X POST "$base_url/api/compare" \
  -H 'Content-Type: application/json' \
  --data '{"source_connection_id":"missing","target_connection_id":"missing","source":{"name":"SIT"},"target":{"name":"UAT"},"scope":[]}')
test "$status" = 400
grep -q 'Select at least one configuration area' "$test_root/no-scope.json"

status=$("${curl_cmd[@]}" -sS -o "$test_root/manual.json" -w '%{http_code}' -X POST "$base_url/api/manual-runs" \
  -H 'Content-Type: application/json' --data '{"source":{"name":"SIT"},"target":{"name":"UAT"}}')
test "$status" = 201
grep -q 'awaiting_artifacts' "$test_root/manual.json"
grep -q 'Manual artifact comparison run created' "$test_root/manual.json"
manual_run_id=$(sed -n 's/.*"id":"\([a-f0-9]\{64\}\)".*/\1/p' "$test_root/manual.json")
test -n "$manual_run_id"

trend=$(${curl_cmd[@]} -fsS "$base_url/api/runs/$manual_run_id/trend/7")
printf '%s' "$trend" | grep -q '"days":7'
printf '%s' "$trend" | grep -q '"runs":'

status=$("${curl_cmd[@]}" -sS -o "$test_root/audit-empty.json" -w '%{http_code}' -X POST "$base_url/api/runs/$manual_run_id/audit-records" \
  -H 'Content-Type: application/json' --data '{}')
test "$status" = 400
grep -q 'Provide approved source_records' "$test_root/audit-empty.json"

status=$("${curl_cmd[@]}" -sS -o "$test_root/audit-before-normalized.json" -w '%{http_code}' -X POST "$base_url/api/runs/$manual_run_id/audit-records" \
  -H 'Content-Type: application/json' --data '{"source_records":[{"component":"components/Object/account.mdl","property":"label","changed_at":"2026-11-24T10:00:00Z","changed_by":{"user_id":"source-1","display_name":"Source Admin","active":true}}]}')
test "$status" = 409
grep -q 'normalized comparison must be available' "$test_root/audit-before-normalized.json"

health=$("${curl_cmd[@]}" -fsS "$base_url/api/health")
printf '%s' "$health" | grep -q '"version":"0.1.0-local"'
printf '%s' "$health" | grep -q '"build":"'
printf '%s' "$health" | grep -q '"checked_at":"'
printf '%s' "$health" | grep -q '"watchdog":'

if [[ "${VAULT_PARITY_TEST_RESTART:-}" = 1 ]]; then
  status=$("${curl_cmd[@]}" -sS -o "$test_root/restart.json" -w '%{http_code}' -X POST "$base_url/api/restart")
  test "$status" = 202
  grep -q 'restart queued' "$test_root/restart.json"
fi

status=$("${curl_cmd[@]}" -sS -o "$test_root/artifact.json" -w '%{http_code}' -X POST "$base_url/api/runs/$manual_run_id/artifacts" \
  -H 'Content-Type: application/json' --data '{"name":"vault-error.csv","content_base64":"QQ=="}')
test "$status" = 201
artifact_stored=$(sed -n 's/.*"stored":"\([^"]*vault-error.csv\)".*/\1/p' "$test_root/artifact.json")
test -n "$artifact_stored"
"${curl_cmd[@]}" -fsS -o /dev/null "$base_url/api/runs/$manual_run_id/artifacts/$artifact_stored"
artifact_run=$("${curl_cmd[@]}" -fsS "$base_url/api/runs/$manual_run_id")
printf '%s' "$artifact_run" | grep -q '"download_count":1'

status=$("${curl_cmd[@]}" -sS -o "$test_root/spaced-artifact.json" -w '%{http_code}' -X POST "$base_url/api/runs/$manual_run_id/artifacts" \
  -H 'Content-Type: application/json' --data '{"name":"Vault Comparision File - Source and Target.csv","content_base64":"QQ=="}')
test "$status" = 201
spaced_artifact_stored=$(sed -n 's/.*"stored":"\([^"]*Vault Comparision File - Source and Target.csv\)".*/\1/p' "$test_root/spaced-artifact.json")
test -n "$spaced_artifact_stored"
encoded_spaced_artifact=${spaced_artifact_stored// /%20}
"${curl_cmd[@]}" -fsS -o /dev/null "$base_url/api/runs/$manual_run_id/artifacts/$encoded_spaced_artifact"

status=$("${curl_cmd[@]}" -sS -o "$test_root/upload.json" -w '%{http_code}' -X POST "$base_url/api/runs/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/artifacts" \
  -H 'Content-Type: application/json' --data '{"name":"report.xlsx","content_base64":"QQ=="}')
test "$status" = 404
grep -q 'Comparison run not found' "$test_root/upload.json"

echo 'backend smoke tests passed'
