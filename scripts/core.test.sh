#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
script="${root}/scripts/core.sh"
dir="$(mktemp -d)"
trap 'rm -rf "${dir}"' EXIT
failed=0

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected '$3', got '$2'"
    failed=1
  fi
}

run() {
  local out status=0
  out="$("$@" 2>&1)" || status=$?
  echo "${out}|${status}"
}

check "both variables are refused" "$(run env MARFA_MONOREPO="${dir}" MARFA_CORE_LOCAL="${dir}" "${script}")" \
  "core.sh: set MARFA_MONOREPO or MARFA_CORE_LOCAL, not both|1"

missing="${dir}/no such folder"
check "a path that does not exist is refused" "$(run env MARFA_CORE_LOCAL="${missing}" "${script}")" \
  "core.sh: ${missing} is not a marfa checkout (no core/bindings/swift/build.sh or no openapi.json)|1"

spaced="${dir}/a marfa checkout"
mkdir -p "${spaced}/core/bindings/swift"
printf '#!/bin/sh\n' >"${spaced}/core/bindings/swift/build.sh"
chmod +x "${spaced}/core/bindings/swift/build.sh"
check "a checkout without openapi.json is refused, and its spaces survive" \
  "$(run env MARFA_CORE_LOCAL="${spaced}" "${script}")" \
  "core.sh: ${spaced} is not a marfa checkout (no core/bindings/swift/build.sh or no openapi.json)|1"

rm "${spaced}/core/bindings/swift/build.sh"
printf '{}' >"${spaced}/openapi.json"
check "a checkout without build.sh is refused" "$(run env MARFA_CORE_LOCAL="${spaced}" "${script}")" \
  "core.sh: ${spaced} is not a marfa checkout (no core/bindings/swift/build.sh or no openapi.json)|1"

printf '#!/bin/sh\n' >"${spaced}/core/bindings/swift/build.sh"
chmod +x "${spaced}/core/bindings/swift/build.sh"
check "a folder that is not a git checkout is refused" "$(run env MARFA_CORE_LOCAL="${spaced}" "${script}")" \
  "core.sh: ${spaced} is not a git checkout|1"

exit "${failed}"
