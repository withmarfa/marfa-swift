#!/usr/bin/env bash
# Fails when a MarfaTesting source holds code outside one `#if DEBUG` block that spans the file.
#
#   scripts/check-testing-debug.sh [directory]   # the default is Sources/MarfaTesting
#
# An app compiles its Release configuration against `MarfaTesting`, so a line outside the block builds in
# Debug and fails there. A file whose only code is that block compiles to nothing in Release.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
dir="${1:-${here}/../Sources/MarfaTesting}"
failed=0
count=0

while IFS= read -r file; do
  count=$((count + 1))
  if [[ "${file}" != *.swift ]]; then
    echo "${file}: not a Swift source, so this check cannot tell what a Release build compiles" >&2
    failed=1
    continue
  fi
  reason="$(awk '
    function fail(why) { print FNR ": " why; bad = 1; exit }
    /^[[:space:]]*($|\/\/)/ { next }
    {
      if (!seen) {
        seen = 1
        if ($0 != "#if DEBUG") fail("the first line of code is not `#if DEBUG`")
      }
      if (closed) fail("code after the `#if DEBUG` block ends")
      if ($0 ~ /^[[:space:]]*#if([[:space:]]|\()/) depth++
      else if ($0 ~ /^[[:space:]]*#(else|elseif)([[:space:]]|$)/ && depth == 1) fail("`#else` or `#elseif` on the `#if DEBUG` block")
      else if ($0 ~ /^[[:space:]]*#endif/) { depth--; if (depth == 0) closed = 1 }
    }
    END {
      if (bad) exit
      if (!seen) print "1: no code"
      else if (!closed) print FNR ": the `#if DEBUG` block is never closed"
    }
  ' "${file}")"
  if [[ -n "${reason}" ]]; then
    echo "${file}:${reason}" >&2
    failed=1
  fi
done < <(find "${dir}" -type f | sort)

if ((count == 0)); then
  echo "${dir}: no files to check" >&2
  failed=1
fi
if ((failed)); then
  echo "::error::A MarfaTesting source holds code outside its \`#if DEBUG\` block, which a Release build of an app would compile." >&2
fi
exit "${failed}"
