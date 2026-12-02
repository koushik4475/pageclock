#!/usr/bin/env bash
set -euo pipefail

# Retry only recognizable dependency/network failures. A genuine test
# assertion failure takes precedence even if another passing test logged an
# expected SocketException or Connection reset while exercising retry logic.
retry_pattern='Received status code 5[0-9]{2}|HTTP/[0-9.]+ 5[0-9]{2}|HTTP response code: 5[0-9]{2}|Gateway Time[- ]out|Connection reset|Connection timed out|Connection refused|Temporary failure|Failed host lookup|Could not resolve host|Name or service not known|Network is unreachable|Failed to establish a new connection|Building native assets failed|Building assets for package:sqlite3 failed|sqlite3.*(download|failed)'
test_failure_pattern='❌|TestFailure|Test failed\\. See exception logs above|[0-9]+ tests? passed, [1-9][0-9]* failed|Expected:|Actual:|Which:'

is_transient_log() {
  local log_file="$1"

  # Flutter suites intentionally exercise socket failures. Do not let those
  # expected diagnostics turn an unrelated assertion failure into a retry.
  if grep -Eiq "$test_failure_pattern" "$log_file"; then
    return 1
  fi

  grep -Eiq "$retry_pattern" "$log_file"
}

if [[ "${1:-}" == "--self-test" ]]; then
  test_timeout='TimeoutException after 0:10:00.000000: Test timed out after 10 minutes.'
  network_timeout='SocketException: Connection timed out'
  http_503='Received status code 503 from package host'

  if printf '%s\\n' "$test_timeout" | grep -Eiq "$retry_pattern"; then
    echo "ERROR: Flutter test timeout was incorrectly classified as transient."
    exit 1
  fi
  if ! printf '%s\\n' "$network_timeout" | grep -Eiq "$retry_pattern"; then
    echo "ERROR: Socket connection timeout was not classified as transient."
    exit 1
  fi
  if ! printf '%s\\n' "$http_503" | grep -Eiq "$retry_pattern"; then
    echo "ERROR: HTTP 503 was not classified as transient."
    exit 1
  fi

  mixed_log="$(mktemp)"
  trap 'rm -f "$mixed_log"' EXIT
  printf '%s\\n' \
    'SocketException: Connection reset by peer (expected retry test diagnostic)' \
    '❌ widget test failed' \
    'Expected: updated description' \
    'Actual: 45' > "$mixed_log"
  if is_transient_log "$mixed_log"; then
    echo "ERROR: Assertion failure was incorrectly retried because a passing test logged a socket error."
    exit 1
  fi

  echo "Flutter test retry classifier self-test passed."
  exit 0
fi

if [[ $# -ne 1 || ! -f "$1" ]]; then
  echo "Usage: $0 <flutter-test-log>" >&2
  exit 2
fi

is_transient_log "$1"
