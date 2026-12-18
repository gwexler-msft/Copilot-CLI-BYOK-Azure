#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
helper="$root/scripts/deploy-register-with-retry.sh"
temporary="$(mktemp -d)"
trap 'rm -rf "$temporary"' EXIT

run_case() {
  local scenario="$1"
  local expected_attempts="$2"
  local expected_status="$3"
  mkdir -p "$temporary/$scenario"
  cat > "$temporary/$scenario/azd" <<'EOF'
#!/usr/bin/env bash
count_file="${TEST_STATE}/azd-count"
count="$(( $(cat "$count_file" 2>/dev/null || echo 0) + 1 ))"
echo "$count" > "$count_file"
case "${TEST_SCENARIO}:${count}" in
  race-once:1)
    echo 'HEAD https://registry.example/logs/run/rawtext.log'
    echo 'RESPONSE 404:'
    echo 'ERROR CODE: BlobNotFound'
    exit 9
    ;;
  race-always:*)
    echo 'HEAD https://registry.example/logs/run/rawtext.log'
    echo 'RESPONSE 404:'
    echo 'ERROR CODE: BlobNotFound'
    exit 9
    ;;
  generic:*)
    echo 'RESPONSE 404:'
    echo 'ERROR CODE: NotBlobRace'
    exit 7
    ;;
esac
exit 0
EOF
  cat > "$temporary/$scenario/guard" <<'EOF'
#!/usr/bin/env bash
count_file="${TEST_STATE}/guard-count"
count="$(( $(cat "$count_file" 2>/dev/null || echo 0) + 1 ))"
echo "$count" > "$count_file"
exit 0
EOF
  chmod +x "$temporary/$scenario/azd" "$temporary/$scenario/guard"
  set +e
  TEST_STATE="$temporary/$scenario" \
    TEST_SCENARIO="$scenario" \
    AZD_EXECUTABLE="$temporary/$scenario/azd" \
    BYOK_REGISTER_DEPLOY_GUARD="$temporary/$scenario/guard" \
    BYOK_REGISTER_DEPLOY_ATTEMPTS=3 \
    BYOK_REGISTER_DEPLOY_DELAY_SECONDS=0 \
    "$helper" comm-dev subscription fixture-cloud >/dev/null 2>&1
  status=$?
  set -e
  attempts="$(cat "$temporary/$scenario/azd-count")"
  guards="$(cat "$temporary/$scenario/guard-count")"
  if [[ "$status" -ne "$expected_status" || "$attempts" -ne "$expected_attempts" ||
        "$guards" -ne "$expected_attempts" ]]; then
    echo "Unexpected retry behavior for $scenario: status=$status attempts=$attempts guards=$guards" >&2
    exit 1
  fi
}

run_case race-once 2 0
run_case race-always 3 9
run_case generic 1 7
echo "PASS: register deploy retries only the exact ACR log publication race and rechecks lifecycle guards."
