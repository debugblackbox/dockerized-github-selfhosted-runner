# Shared setup for runner-common tests.
# Creates an isolated RUNNER_HOME with a stub config.sh, and puts the
# stub binaries first on PATH so no real curl/sleep is ever invoked.

rc_test_setup() {
  RC_TESTDIR="$(mktemp -d)"
  export RC_TESTDIR

  export RUNNER_HOME="${RC_TESTDIR}/actions-runner"
  mkdir -p "${RUNNER_HOME}"

  export RC_STUB_CURL_LOG="${RC_TESTDIR}/curl.log"
  export RC_STUB_SLEEP_LOG="${RC_TESTDIR}/sleep.log"
  export RC_STUB_CONFIG_LOG="${RC_TESTDIR}/config.log"

  export GITHUB_OWNER="acme"
  export GITHUB_REPO="widgets"
  export GITHUB_PAT="pat-123"

  export PATH="${BATS_TEST_DIRNAME}/helpers/stub-bin:${PATH}"

  cat > "${RUNNER_HOME}/config.sh" <<'STUB'
#!/usr/bin/env bash
# Test stub for the GitHub runner's config.sh. Reproduces the real
# "already configured" guard so idempotency can be verified.
printf '%s\n' "$*" >> "${RC_STUB_CONFIG_LOG:-/dev/null}"

if [ "${1:-}" = "remove" ]; then
  # Deliberately narrow: deletes only what the real config.sh remove would.
  # If this also removed .credentials_rsaparams / .credentials_migrated it
  # would mask rc__rm_config_files and make its tests vacuous.
  rm -f .runner .credentials
  exit 0
fi

if [ -f .runner ]; then
  echo "Cannot configure the runner because it is already configured." >&2
  exit 1
fi

touch .runner .credentials
STUB
  chmod +x "${RUNNER_HOME}/config.sh"
}

rc_test_teardown() {
  if [ -n "${RC_TESTDIR:-}" ]; then
    rm -rf "${RC_TESTDIR}"
  fi
}
