#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
check="${root}/scripts/check-testing-debug.sh"
dir="$(mktemp -d)"
trap 'rm -rf "${dir}"' EXIT
failed=0

check_equal() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected '$3', got '$2'"
    failed=1
  fi
}

# Writes the file's lines, one per argument, into a fresh directory named for the case.
fixture() {
  local name="$1"
  shift
  mkdir -p "${dir}/${name}"
  printf '%s\n' "$@" >"${dir}/${name}/File.swift"
}

# "pass", or each message the check prints with the directory taken off.
verdict() {
  local out status=0
  out="$("${check}" "${dir}/$1" 2>&1)" || status=$?
  if ((status == 0)); then
    echo pass
  else
    grep -v '^::error' <<<"${out}" | sed "s#${dir}/$1/\{0,1\}##" | tr '\n' ';'
  fi
}

fixture whole '// a header' '' '#if DEBUG' 'import Foundation' 'public struct A {}' '#endif'
check_equal "a file that is one #if DEBUG block passes" "$(verdict whole)" "pass"

fixture nested '#if DEBUG' '#if canImport(Foundation)' 'import Foundation' '#else' 'import Glibc' '#endif' '#endif'
check_equal "a nested #if with its own #else passes" "$(verdict nested)" "pass"

fixture before 'import Foundation' '#if DEBUG' 'public struct A {}' '#endif'
check_equal "an import before the block fails" "$(verdict before)" "File.swift:1: the first line of code is not \`#if DEBUG\`;"

fixture after '#if DEBUG' 'public struct A {}' '#endif' 'public struct B {}'
check_equal "code after the block fails" "$(verdict after)" "File.swift:4: code after the \`#if DEBUG\` block ends;"

fixture second '#if DEBUG' '#endif' '#if DEBUG' '#endif'
check_equal "a second block fails" "$(verdict second)" "File.swift:3: code after the \`#if DEBUG\` block ends;"

fixture other '#if os(macOS)' 'public struct A {}' '#endif'
check_equal "a block on another condition fails" "$(verdict other)" "File.swift:1: the first line of code is not \`#if DEBUG\`;"

fixture otherwise '#if DEBUG' 'public struct A {}' '#else' 'public struct B {}' '#endif'
check_equal "an #else on the block fails" "$(verdict otherwise)" "File.swift:3: \`#else\` or \`#elseif\` on the \`#if DEBUG\` block;"

fixture open '#if DEBUG' 'public struct A {}'
check_equal "a block never closed fails" "$(verdict open)" "File.swift:2: the \`#if DEBUG\` block is never closed;"

fixture empty '// only a comment' ''
check_equal "a file with no code fails" "$(verdict empty)" "File.swift:1: no code;"

fixture second_file '#if DEBUG' '#endif'
printf 'public struct B {}\n' >"${dir}/second_file/Other.swift"
check_equal "one bad file among good ones fails" "$(verdict second_file)" "Other.swift:1: the first line of code is not \`#if DEBUG\`;"

fixture resource '#if DEBUG' '#endif'
: >"${dir}/resource/data.json"
check_equal "a file that is not Swift fails" "$(verdict resource)" "data.json: not a Swift source, so this check cannot tell what a Release build compiles;"

mkdir -p "${dir}/none"
check_equal "a directory with no files fails" "$(verdict none)" ": no files to check;"

check_equal "MarfaTesting passes its own check" "$("${check}" >/dev/null 2>&1 && echo 0 || echo 1)" "0"

exit "${failed}"
