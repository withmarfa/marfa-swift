#!/usr/bin/env bash
#   scripts/core.sh                              # fetches the pinned commit into .build/marfa
#   MARFA_MONOREPO=<checkout> scripts/core.sh    # a clean checkout already at the pin
#   MARFA_CORE_LOCAL=<checkout> scripts/core.sh   # any marfa checkout, changes included; never the pin
#   MARFA_GENERATOR_BUILD=<dir> scripts/core.sh  # builds the generator there
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
pin="$(tr -d '[:space:]' <"${root}/core.pin")"

marker="${root}/Frameworks/.local-core"

if [[ -n "${MARFA_MONOREPO:-}" && -n "${MARFA_CORE_LOCAL:-}" ]]; then
  echo "core.sh: set MARFA_MONOREPO or MARFA_CORE_LOCAL, not both" >&2
  exit 1
fi

if [[ -n "${MARFA_CORE_LOCAL:-}" ]]; then
  src="${MARFA_CORE_LOCAL}"
  if [[ ! -x "${src}/core/bindings/swift/build.sh" || ! -f "${src}/openapi.json" ]]; then
    echo "core.sh: ${src} is not a marfa checkout (no core/bindings/swift/build.sh or no openapi.json)" >&2
    exit 1
  fi
  if ! head="$(git -C "${src}" rev-parse HEAD 2>/dev/null)"; then
    echo "core.sh: ${src} is not a git checkout" >&2
    exit 1
  fi
  if [[ -n "$(git -C "${src}" status --porcelain)" ]]; then
    head="${head} + changes"
  fi
  echo "core.sh: LOCAL BUILD from ${src} at ${head}, not from core.pin (${pin})." >&2
  echo "core.sh: do not commit the regenerated Sources/MarfaCore, Sources/MarfaTypes or Sources/MarfaAPI/Generated; run scripts/core.sh without MARFA_CORE_LOCAL to restore them." >&2
elif [[ -n "${MARFA_MONOREPO:-}" ]]; then
  src="${MARFA_MONOREPO}"
  head="$(git -C "${src}" rev-parse HEAD)"
  if [[ "${head}" != "${pin}" ]]; then
    echo "core.sh: ${src} is at ${head}, and core.pin names ${pin}" >&2
    exit 1
  fi
  if [[ -n "$(git -C "${src}" status --porcelain)" ]]; then
    echo "core.sh: ${src} has changes on top of ${pin}" >&2
    exit 1
  fi
else
  src="${root}/.build/marfa"
  if [[ ! -d "${src}/.git" ]]; then
    git clone --quiet --no-checkout https://github.com/withmarfa/marfa.git "${src}"
  fi
  git -C "${src}" fetch --quiet origin "${pin}"
  git -C "${src}" checkout --quiet --detach "${pin}"
fi

"${src}/core/bindings/swift/build.sh"

built="${src}/core/bindings/swift/MarfaCore"
mkdir -p "${root}/Frameworks"
if [[ -n "${MARFA_CORE_LOCAL:-}" ]]; then
  printf '%s\n%s\n' "${src}" "${head}" >"${marker}"
fi
rm -rf "${root}/Frameworks/MarfaCoreFFI.xcframework"
cp -R "${built}/MarfaCoreFFI.xcframework" "${root}/Frameworks/"
rm -rf "${root}/Sources/MarfaCore"
cp -R "${built}/Sources/MarfaCore" "${root}/Sources/MarfaCore"

scratch="${MARFA_GENERATOR_BUILD:-${root}/generator/.build}"
swift build --disable-keychain --quiet -c release --package-path "${root}/generator" --scratch-path "${scratch}" \
  --product swift-openapi-generator
node "${root}/generator/generate.mjs" \
  "${scratch}/release/swift-openapi-generator" "${src}/openapi.json" "${root}/Sources/MarfaTypes" \
  "${root}/Sources/MarfaAPI/Generated"

if [[ -z "${MARFA_CORE_LOCAL:-}" ]]; then
  rm -f "${marker}"
fi
