#!/usr/bin/env bash
# Whether a change can affect `Build + test`.
#
#   scripts/ci-changes.sh     # in CI: writes validate=true|false to GITHUB_OUTPUT
#   scripts/ci-changes.sh -   # prints the answer for NUL-separated paths on stdin
#
# A push to main is classified only when the commit before it had a green `ci.yml` run, so a commit
# that touches nothing the job reads never shows green on top of one that was red or unchecked.
set -euo pipefail

affects() {
  case "$1" in
    scripts/ci-changes.sh | .github/workflows/*) return 0 ;;
    .github/*) return 1 ;;
    fixtures/* | */fixtures/*) return 0 ;;
    *.md | LICENSE | .claude/* | .codex/* | .githooks/*) return 1 ;;
    *) return 0 ;;
  esac
}

answer() {
  local path seen=false
  while IFS= read -r -d '' path; do
    seen=true
    if affects "${path}"; then
      echo true
      return
    fi
  done
  # An empty diff cannot be told apart from an unread one.
  if [[ "${seen}" == true ]]; then echo false; else echo true; fi
}

previous_green() {
  local count
  count="$(gh api "repos/${GITHUB_REPOSITORY}/actions/workflows/ci.yml/runs?head_sha=${BASE}&event=push&branch=main&status=success&per_page=1" --jq .total_count)" || return 1
  [[ "${count}" =~ ^[0-9]+$ ]] && ((count > 0))
}

classify() {
  local list
  [[ "${BASE:-}" =~ ^[0-9a-f]{40}$ && "${HEAD:-}" =~ ^[0-9a-f]{40}$ ]] || return 1
  if [[ "${GITHUB_EVENT_NAME}" == push ]]; then
    git merge-base --is-ancestor "${BASE}" "${HEAD}" || return 1
    previous_green || return 1
  fi
  list="$(mktemp)"
  if git diff --name-only --no-renames -z "${BASE}...${HEAD}" -- >"${list}"; then
    answer <"${list}"
    rm -f "${list}"
  else
    rm -f "${list}"
    return 1
  fi
}

if [[ "${1:-}" == - ]]; then
  answer
  exit
fi

validate=true
case "${GITHUB_EVENT_NAME:-}" in
  pull_request | push)
    if ! validate="$(classify)"; then
      validate=true
      echo "Could not classify the change; running the job."
    fi
    ;;
esac
echo "validate=${validate}"
echo "validate=${validate}" >>"${GITHUB_OUTPUT:-/dev/null}"
