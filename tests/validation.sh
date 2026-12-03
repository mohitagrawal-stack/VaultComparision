#!/usr/bin/env bash
set -euo pipefail

# Runs the pure client-side connection validation tests in Chromium.
base_url="${1:-http://127.0.0.1:8080}"
browser=(/usr/local/gitpod/shared/utils browser)

"${browser[@]}" start >/dev/null
"${browser[@]}" navigate "$base_url/tests/validation.test.html" >/dev/null
"${browser[@]}" call browser_wait_for '{"text":"tests passed","timeout":10000}' >/dev/null
result=$("${browser[@]}" call browser_evaluate '{"function":"() => ({status: document.body.dataset.testStatus, summary: document.querySelector(\"#summary\")?.textContent})"}')
printf '%s\n' "$result"
grep -q '\\"status\\": \\"pass\\"' <<<"$result"
grep -Eq '[0-9]+/[0-9]+ tests passed' <<<"$result"
echo 'Validation tests passed'
