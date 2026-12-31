#!/usr/bin/env bash
# The decision and the path check of .github/workflows/pin-bump.yml.
#
#   scripts/pin-bump.sh decide <current-pin> <release-commit> <open-bumps>
#   scripts/pin-bump.sh peel <tag> < `git ls-remote` output
#   scripts/pin-bump.sh check < NUL-separated paths
#
# <release-commit> is the commit of the tag of marfa's newest published release; <open-bumps> is how
# many open pull requests change `core.pin`. `decide` prints `bump` or `skip: <reason>`.
# `peel` prints the commit a tag points at, the peeled line when the tag is annotated.
# `check` refuses a change to anything but the pin and what `core.sh` and `icons.mjs` generate.
set -euo pipefail

sha='^[0-9a-f]{40}$'

decide() {
  local current="$1" release="$2" open="$3"
  if [[ ! "${current}" =~ ${sha} ]]; then
    echo "pin-bump.sh: '${current}' is not a commit" >&2
    exit 1
  fi
  if [[ ! "${release}" =~ ${sha} ]]; then
    echo "pin-bump.sh: '${release}' is not a commit" >&2
    exit 1
  fi
  if [[ ! "${open}" =~ ^[0-9]+$ ]]; then
    echo "pin-bump.sh: '${open}' is not a count" >&2
    exit 1
  fi
  if [[ "${current}" == "${release}" ]]; then
    echo "skip: the pin is marfa's newest release already"
  elif ((open > 0)); then
    echo "skip: a pull request that moves the pin is open"
  else
    echo bump
  fi
}

peel() {
  local tag="$1" lines commit
  lines="$(cat)"
  commit="$(awk -v ref="refs/tags/${tag}^{}" '$2 == ref { print $1 }' <<<"${lines}")"
  if [[ -z "${commit}" ]]; then
    commit="$(awk -v ref="refs/tags/${tag}" '$2 == ref { print $1 }' <<<"${lines}")"
  fi
  if [[ ! "${commit}" =~ ${sha} ]]; then
    echo "pin-bump.sh: the tag '${tag}' does not name a commit" >&2
    exit 1
  fi
  echo "${commit}"
}

check() {
  local path seen=false outside=()
  while IFS= read -r -d '' path; do
    seen=true
    case "${path}" in
      core.pin) ;;
      Sources/MarfaCore/* | Sources/MarfaTypes/* | Sources/MarfaAPI/Generated/*) ;;
      Sources/MarfaIcons/LucideIconSet.swift | Sources/MarfaIcons/Lucide.xcassets/*) ;;
      Sources/MarfaBrandIcons/SimpleIconsIconSet.swift | Sources/MarfaBrandIcons/SimpleIcons.xcassets/*) ;;
      *) outside+=("${path}") ;;
    esac
  done
  if [[ "${seen}" == false ]]; then
    echo "pin-bump.sh: the bump changes nothing" >&2
    exit 1
  fi
  if ((${#outside[@]} > 0)); then
    echo "::error::The bump changes paths other than the pin and the generated sources:"
    printf '%s\n' "${outside[@]}"
    exit 1
  fi
}

case "${1:-}" in
  decide) decide "${2:?}" "${3:?}" "${4:?}" ;;
  peel) peel "${2:?}" ;;
  check) check ;;
  *)
    echo "usage: scripts/pin-bump.sh decide <current-pin> <release-commit> <open-bumps>" >&2
    echo "       scripts/pin-bump.sh peel <tag> < ls-remote-output" >&2
    echo "       scripts/pin-bump.sh check < NUL-separated-paths" >&2
    exit 2
    ;;
esac
