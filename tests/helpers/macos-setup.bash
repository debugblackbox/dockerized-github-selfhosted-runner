# Shared setup for the macOS backend tests.
#
# Everything is sandboxed under a temp MR_ROOT and a temp HOME so no test can
# touch the real ~/actions-runners or ~/Library/LaunchAgents. launchctl is
# stubbed by default; only tests/macos-launchd-integration.bats uses the real one.

mr_test_setup() {
  MR_TESTDIR="$(mktemp -d)"
  export MR_TESTDIR

  export MR_ROOT="${MR_TESTDIR}/actions-runners"
  export HOME="${MR_TESTDIR}/home"
  mkdir -p "${HOME}/Library/LaunchAgents" "${HOME}/Library/Logs" "${MR_ROOT}"

  export RUNNER_SERVICE_PREFIX="com.ghrunner.test"

  # Hermetic against a real macos/.env on the machine running the tests: the
  # CLI would otherwise source it and silently override whatever credentials
  # (or absence of credentials) a test set up. Point at a path that never
  # exists unless a test deliberately creates it.
  export MR_ENV_FILE="${MR_TESTDIR}/no-such-env"

  export GITHUB_OWNER="acme"
  export GITHUB_REPO="widgets"
  export GITHUB_PAT="pat-123"

  export MR_STUB_LAUNCHCTL_LOG="${MR_TESTDIR}/launchctl.log"
  export RC_STUB_CURL_LOG="${MR_TESTDIR}/curl.log"
  export RC_STUB_SLEEP_LOG="${MR_TESTDIR}/sleep.log"
  export RC_STUB_CONFIG_LOG="${MR_TESTDIR}/config.log"

  # Stub launchd + the shared curl/sleep stubs from plan 1.
  mkdir -p "${MR_TESTDIR}/stub-bin"
  cat > "${MR_TESTDIR}/stub-bin/launchctl" <<'STUB'
#!/usr/bin/env bash
# Test stub for launchctl. Records the subcommand and arguments; never touches
# the real launchd. MR_STUB_LAUNCHCTL_FAIL makes it exit non-zero.
printf '%s\n' "$*" >> "${MR_STUB_LAUNCHCTL_LOG:-/dev/null}"
if [ -n "${MR_STUB_LAUNCHCTL_FAIL:-}" ]; then
  echo "stub launchctl: forced failure" >&2
  exit 1
fi
exit 0
STUB
  chmod +x "${MR_TESTDIR}/stub-bin/launchctl"

  export PATH="${MR_TESTDIR}/stub-bin:${BATS_TEST_DIRNAME}/helpers/stub-bin:${PATH}"
}

# Create a fake GitHub runner distribution inside a runner dir, so the
# supervisor has a config.sh and run.sh to drive.
mr_test_make_runner_dist() {
  local dir="$1"
  mkdir -p "${dir}"

  cat > "${dir}/config.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${RC_STUB_CONFIG_LOG:-/dev/null}"
if [ "${1:-}" = "remove" ]; then
  rm -f .runner .credentials
  exit 0
fi
if [ -f .runner ]; then
  echo "Cannot configure the runner because it is already configured." >&2
  exit 1
fi
touch .runner .credentials
STUB

  cat > "${dir}/run.sh" <<'STUB'
#!/usr/bin/env bash
echo "STUB run.sh: served a job"
exit 0
STUB

  chmod +x "${dir}/config.sh" "${dir}/run.sh"
}

mr_test_teardown() {
  if [ -n "${MR_TESTDIR:-}" ]; then
    # Absolute path: tests/macos-common.bats intentionally truncates PATH to
    # exercise mr_preflight's "tool missing" branch, and that truncation
    # leaks into teardown (same bats process). A bare `rm` would then fail
    # to resolve, so resolve it explicitly rather than relying on PATH.
    /bin/rm -rf "${MR_TESTDIR}"
  fi
}
