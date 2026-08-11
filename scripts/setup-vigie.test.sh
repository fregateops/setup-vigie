#!/usr/bin/env bash
# Unit tests for the pure helpers in setup-vigie.sh. No test framework needed.
set -uo pipefail

# shellcheck source=./setup-vigie.sh disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/setup-vigie.sh"

fails=0

# expect_eq description actual expected
expect_eq() {
  if [[ "${2}" == "${3}" ]]; then
    echo "ok   - ${1}"
  else
    echo "FAIL - ${1}: got '${2}', want '${3}'"
    fails=$((fails + 1))
  fi
}

# expect_fail description -- cmd...   (asserts non-zero exit)
expect_fail() {
  local desc="${1}"; shift
  if "${@}" >/dev/null 2>&1; then
    echo "FAIL - ${desc}: expected non-zero exit"
    fails=$((fails + 1))
  else
    echo "ok   - ${desc}"
  fi
}

expect_eq "map_os Linux"       "$(map_os Linux)"       "linux"
expect_eq "map_os macOS"       "$(map_os macOS)"       "darwin"
expect_eq "map_os Windows"     "$(map_os Windows)"     "windows"
expect_fail "map_os unknown"   map_os Solaris

expect_eq "map_arch X64"       "$(map_arch X64)"       "amd64"
expect_eq "map_arch ARM64"     "$(map_arch ARM64)"     "arm64"
expect_fail "map_arch unknown" map_arch mips

expect_eq "archive linux amd64"   "$(archive_name linux amd64)"     "vigie_linux_amd64.tar.gz"
expect_eq "archive darwin arm64"  "$(archive_name darwin arm64)"    "vigie_darwin_arm64.tar.gz"
expect_eq "archive windows amd64" "$(archive_name windows amd64)"   "vigie_windows_amd64.zip"

expect_eq "binary linux"    "$(binary_name linux)"    "vigie"
expect_eq "binary windows"  "$(binary_name windows)"  "vigie.exe"

expect_eq "normalize bare"    "$(normalize_version 0.4.0)"   "v0.4.0"
expect_eq "normalize tagged"  "$(normalize_version v0.4.0)"  "v0.4.0"

if [[ "${fails}" -eq 0 ]]; then
  echo "All tests passed."
else
  echo "${fails} test(s) failed." >&2
  exit 1
fi
