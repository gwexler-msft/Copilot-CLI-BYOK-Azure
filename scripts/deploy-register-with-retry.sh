#!/usr/bin/env bash
set -uo pipefail

environment_name="${1:?Environment name is required.}"
subscription_id="${2:?Subscription ID is required.}"
cloud="${3:?Cloud is required.}"
azd_executable="${AZD_EXECUTABLE:-azd}"
guard_script="${BYOK_REGISTER_DEPLOY_GUARD:-scripts/check-private-client-access-hold.sh}"
max_attempts="${BYOK_REGISTER_DEPLOY_ATTEMPTS:-3}"
delay_seconds="${BYOK_REGISTER_DEPLOY_DELAY_SECONDS:-20}"

is_acr_log_publication_race() {
  local output_file="$1"
  grep -Fq 'rawtext.log' "$output_file" &&
    grep -Fq 'RESPONSE 404:' "$output_file" &&
    grep -Fq 'ERROR CODE: BlobNotFound' "$output_file"
}

case "$max_attempts" in
  [1-9]|[1-9][0-9]) ;;
  *) echo "::error::BYOK_REGISTER_DEPLOY_ATTEMPTS must be a positive integer no greater than 99." >&2; exit 2 ;;
esac
case "$delay_seconds" in
  0|[1-9]|[1-9][0-9]|[1-9][0-9][0-9]) ;;
  *) echo "::error::BYOK_REGISTER_DEPLOY_DELAY_SECONDS must be a nonnegative integer no greater than 999." >&2; exit 2 ;;
esac

for attempt in $(seq 1 "$max_attempts"); do
  bash "$guard_script" \
    -EnvironmentName "$environment_name" \
    -SubscriptionId "$subscription_id" \
    -Cloud "$cloud" \
    -IncludeCallerTransition \
    -IncludeActiveDeployments || exit $?

  echo "::group::azd deploy register attempt ${attempt}/${max_attempts}"
  output_file="$(mktemp)"
  "$azd_executable" deploy register --no-prompt 2>&1 | tee "$output_file"
  exit_code=${PIPESTATUS[0]}
  echo "::endgroup::"

  if [ "$exit_code" -eq 0 ]; then
    rm -f "$output_file"
    exit 0
  fi
  if ! is_acr_log_publication_race "$output_file" || [ "$attempt" -ge "$max_attempts" ]; then
    rm -f "$output_file"
    exit "$exit_code"
  fi

  rm -f "$output_file"
  echo "::warning::azd register deploy hit the ACR Tasks log-publication race; retrying in ${delay_seconds}s."
  sleep "$delay_seconds"
done
