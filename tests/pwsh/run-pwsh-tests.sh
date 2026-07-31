#!/usr/bin/env bash
# Run the PowerShell (Pester) suite.
#
# PWSH may point at any pwsh 7+ binary. On the development Mac it is an
# unpacked tarball in the scratch dir; in CI it is the runner's own pwsh.
set -euo pipefail

PWSH="${PWSH:-pwsh}"
if ! command -v "${PWSH}" >/dev/null 2>&1 && [ ! -x "${PWSH}" ]; then
  echo "ERROR: pwsh not found. Set PWSH to a PowerShell 7+ binary." >&2
  exit 1
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

"${PWSH}" -NoProfile -Command "
\$ProgressPreference = 'SilentlyContinue'
Import-Module Pester -MinimumVersion 6.0.0
\$config = New-PesterConfiguration
\$config.Run.Path = '${HERE}'
\$config.Run.Exit = \$true
\$config.Output.Verbosity = 'Detailed'
\$config.Should.ErrorAction = 'Stop'
Invoke-Pester -Configuration \$config
"
