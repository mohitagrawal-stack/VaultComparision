#!/usr/bin/env bash
# Runs the API smoke tests with the Perl backend instrumented by Devel::Cover.
# It uses a temporary data directory, so no report history from the running
# utility is changed.  The normal backend is stopped only by the caller while
# this isolated test server owns port 8080.
set -euo pipefail

project_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$project_root"

# Devel::Cover is installed in the local Perl library on this development host.
# Add its architecture-specific path directly because local::lib is not part of
# the base image.
if [[ -d /home/vscode/perl5/lib/perl5 ]]; then
  export PERL5LIB="/home/vscode/perl5/lib/perl5/x86_64-linux-gnu-thread-multi:/home/vscode/perl5/lib/perl5${PERL5LIB:+:$PERL5LIB}"
  export PATH="/home/vscode/perl5/bin:$PATH"
fi
perl -e 'require Devel::Cover; 1' 2>/dev/null || {
  echo 'Devel::Cover is not installed. Install it first, then rerun tests/coverage.sh.' >&2
  exit 1
}

coverage_db="$project_root/cover_db"
coverage_html="$project_root/coverage-html"
coverage_port=18080
coverage_url="http://127.0.0.1:$coverage_port"
test_root=$(mktemp -d)
server_log="$test_root/coverage-server.log"
server_pid=''

cleanup() {
  if [[ -n "$server_pid" ]] && kill -0 "$server_pid" 2>/dev/null; then
    kill -TERM "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf "$test_root"
}
trap cleanup EXIT

rm -rf "$coverage_db" "$coverage_html"
VAULT_PARITY_ROOT="$test_root" VAULT_PARITY_PORT="$coverage_port" perl -MDevel::Cover server.pl >"$server_log" 2>&1 &
server_pid=$!

ready=''
for _attempt in $(seq 1 50); do
  if curl -fsS "$coverage_url/api/capabilities" >/dev/null 2>&1; then
    ready='yes'
    break
  fi
  sleep 0.1
done
if [[ -z "$ready" ]]; then
  cat "$server_log" >&2 || true
  echo 'Instrumented coverage server did not start.' >&2
  exit 1
fi

VAULT_PARITY_TEST_RESTART=1 bash tests/backend-smoke.sh "$coverage_url"
kill -TERM "$server_pid"
wait "$server_pid"
server_pid=''

# Exercise the parser, normalization, scope, workbook, dashboard, and
# downtime-report unit paths in the same Devel::Cover database.
DEVEL_COVER_DB="$coverage_db" perl -MDevel::Cover tests/normalized-diff.test.pl

cover -report text -select server.pl >"$project_root/coverage-detail.txt"
sed -n '1,12p' "$project_root/coverage-detail.txt" | tee "$project_root/coverage-summary.txt"
cover -report html -select server.pl -outputdir "$coverage_html" >/dev/null 2>&1
echo "HTML coverage report: $coverage_html/coverage.html"
