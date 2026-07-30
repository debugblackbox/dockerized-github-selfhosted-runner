#!/usr/bin/env bats
#
# Uses the REAL launchctl. Every other test stubs it.
#
# Scope: prove a rendered plist is loadable, and that `disable` persists in
# launchd's override database while `enable` clears it — the mechanism the
# `stop`/`start` commands depend on for surviving a reboot.
#
# Safety: a unique disposable label, a trivial program, and a teardown that
# boots out, re-enables, and deletes the plist even on failure. A leaked agent
# would auto-start at the user's next login.

setup() {
  set -o pipefail

  command -v launchctl >/dev/null || skip "launchctl unavailable"
  [ "$(uname -s)" = "Darwin" ] || skip "macOS only"

  LD_TESTDIR="$(mktemp -d)"

  # A STABLE label, deliberately not suffixed with $$.
  #
  # One test must call `launchctl disable` (proving the override persists is the
  # whole point). Teardown calls `launchctl enable` to undo it — but `enable`
  # only flips the entry to "enabled", it does not remove it, and the override
  # database is root-owned so it cannot be pruned without sudo. With a
  # per-run-unique label every run would leave a new permanent entry and they
  # would accumulate without bound. A fixed label reuses one entry forever.
  #
  # Safe because this file is not run in parallel and teardown always boots the
  # agent out, so no two runs can hold the same label simultaneously.
  LD_LABEL="com.ghrunner.itest"
  LD_PLIST="${HOME}/Library/LaunchAgents/${LD_LABEL}.plist"
  LD_DOMAIN="gui/$(id -u)"
  LD_MARKER="${LD_TESTDIR}/ran"

  mkdir -p "${HOME}/Library/LaunchAgents"

  cat > "${LD_TESTDIR}/prog.sh" <<PROG
#!/bin/bash
touch "${LD_MARKER}"
# Stay alive briefly so the agent is observably loaded, then exit cleanly.
/bin/sleep 5
PROG
  chmod +x "${LD_TESTDIR}/prog.sh"

  cat > "${LD_PLIST}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>${LD_LABEL}</string>
    <key>ProgramArguments</key>
    <array><string>/bin/bash</string><string>${LD_TESTDIR}/prog.sh</string></array>
    <key>RunAtLoad</key><true/>
    <key>StandardOutPath</key><string>${LD_TESTDIR}/out.log</string>
    <key>StandardErrorPath</key><string>${LD_TESTDIR}/out.log</string>
</dict>
</plist>
PLIST
}

teardown() {
  if [ -n "${LD_LABEL:-}" ]; then
    launchctl bootout "${LD_DOMAIN}/${LD_LABEL}" >/dev/null 2>&1 || true
    # Clear any override this test wrote, so nothing persists for the user.
    launchctl enable "${LD_DOMAIN}/${LD_LABEL}" >/dev/null 2>&1 || true
  fi
  rm -f "${LD_PLIST:-}"
  rm -rf "${LD_TESTDIR:-}"
}

@test "a generated plist passes plutil validation" {
  run plutil -lint "${LD_PLIST}"
  [ "$status" -eq 0 ]
}

@test "real launchctl can bootstrap and run the agent" {
  run launchctl bootstrap "${LD_DOMAIN}" "${LD_PLIST}"
  [ "$status" -eq 0 ]

  local waited=0
  while [ ! -f "${LD_MARKER}" ] && [ "${waited}" -lt 50 ]; do
    /bin/sleep 0.2
    waited=$(( waited + 1 ))
  done
  [ -f "${LD_MARKER}" ]

  run launchctl print "${LD_DOMAIN}/${LD_LABEL}"
  [ "$status" -eq 0 ]
}

@test "disable persists in launchd's override database and enable clears it" {
  launchctl bootstrap "${LD_DOMAIN}" "${LD_PLIST}" >/dev/null 2>&1 || true

  run launchctl disable "${LD_DOMAIN}/${LD_LABEL}"
  [ "$status" -eq 0 ]

  # print-disabled reads the persisted override database — this is exactly
  # what makes `runners stop` survive a reboot.
  #
  # Format verified on this macOS (Darwin 24.6.0): entries render as
  #   "com.example.label" => disabled
  #   "com.example.label" => enabled
  # NOT "=> true". Asserting the wrong token would make this test vacuous.
  run launchctl print-disabled "${LD_DOMAIN}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"\"${LD_LABEL}\" => disabled"* ]] || return 1

  run launchctl enable "${LD_DOMAIN}/${LD_LABEL}"
  [ "$status" -eq 0 ]

  # Assert the POSITIVE post-state. Checking merely "not disabled" would pass
  # even if the label vanished from the database for an unrelated reason.
  run launchctl print-disabled "${LD_DOMAIN}"
  [[ "$output" == *"\"${LD_LABEL}\" => enabled"* ]] || return 1
}

@test "bootout on a never-loaded label fails, which is why wrappers tolerate it" {
  launchctl bootout "${LD_DOMAIN}/${LD_LABEL}" >/dev/null 2>&1 || true
  run launchctl bootout "${LD_DOMAIN}/com.ghrunner.itest.definitely-absent"
  [ "$status" -ne 0 ]
}
