#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
check_comments="${root}/scripts/check-comments.sh"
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

repo="${dir}/repo"
git init -q "${repo}"
git -C "${repo}" config user.email test@example.invalid
git -C "${repo}" config user.name test

# A fixture writes a whole-line comment with "@@" for "//" and "%" for "#", so that no line of this file is itself one.
put() {
  local content="$2" slash=/ hash='#'
  content="${content//@/${slash}}"
  mkdir -p "$(dirname "${repo}/$1")"
  printf '%s\n' "${content//%/${hash}}" >"${repo}/$1"
}

commit() {
  git -C "${repo}" add -A
  git -C "${repo}" commit -q -m "$1"
}

run_check() {
  (cd "${repo}" && BASE="$(git rev-parse HEAD~1)" HEAD="$(git rev-parse HEAD)" "${check_comments}" 2>&1)
}

# "pass", or the path:line pairs the check names for the lines added by the last commit.
verdict() {
  local out status=0
  out="$(run_check)" || status=$?
  if ((status == 0)); then
    echo pass
  else
    sed -n 's/^::error file=\([^,]*\),line=\([0-9]*\)::.*/\1:\2/p' <<<"${out}" | tr '\n' ' ' | sed 's/ $//'
  fi
}

# case_of <description> <path> <expected> <content>: a base commit with one line, then a commit with the content.
case_of() {
  put "$2" 'let base = 1'
  commit base
  put "$2" "$4"
  commit change
  check "$1" "$(verdict)" "$3"
}

case_of "an issue number in a Swift comment fails" a.swift a.swift:2 'let base = 1
@@ see #123'
case_of "an issue number in a doc comment fails" a.swift a.swift:1 '@@@ Fixed by #45.
let base = 1'
case_of "a repository issue reference fails" a.swift a.swift:1 '@@ withmarfa/marfa#2526
let base = 1'
case_of "an issue link fails" a.swift a.swift:1 '@@ https://github.com/withmarfa/marfa/issues/12
let base = 1'
case_of "a pull request link fails" a.swift a.swift:1 '@@ https://github.com/withmarfa/marfa-swift/pull/12
let base = 1'
case_of "an issue of another organization passes" a.swift pass '@@ apple/swift#12 and https://github.com/apple/swift/issues/12
let base = 1'
case_of "TODO fails" a.swift a.swift:1 '@@ TODO later
let base = 1'
case_of "FIXME fails" a.swift a.swift:2 'let base = 1
@@ FIXME'
case_of "a word that holds todo in lower case passes" a.swift pass '@@ a todolist
let base = 1'
case_of "previously fails" a.swift a.swift:1 '@@ This was previously a cache.
let base = 1'
case_of "used to be fails" a.swift a.swift:1 '@@@ It used to be public.
let base = 1'
case_of "no longer passes" a.swift pass '@@@ A credential the keychain no longer holds.
let base = 1'

case_of "a hash number in a shell comment fails" a.sh a.sh:1 '% fixes #7
let base = 1'
case_of "TODO in YAML fails" a.yml a.yml:2 'name: x
% TODO later'
case_of "a slash comment in a script fails" a.mjs a.mjs:2 'let base = 1
@@ FIXME'

case_of "#if passes" a.swift pass '#if DEBUG
let base = 1
#endif'
case_of "#available passes" a.swift pass 'if #available(macOS 27, *) { let base = 1 }'
# shellcheck disable=SC2016
case_of "an array length in shell passes" a.sh pass 'echo "${#x[@]}" ${#y} $#
x=${z#TODO}'
case_of "a shebang passes" a.sh pass '#!/usr/bin/env bash
echo hi'
case_of "a trailing banned comment is an accepted gap and passes" a.swift pass 'let a = 2 // TODO later
let base = 1'
case_of "a hash and a slash pair inside a Swift string pass" a.swift pass 'let a = "see #123 and TODO // previously"
let base = 1'
case_of "a raw multi-line string with no comment-like line passes" a.swift pass 'let a = #"""
  {"url": "https://example.invalid/a", "n": "#1"}
  """#
let base = 1'
case_of "a banned comment after a raw multi-line string fails" a.swift a.swift:5 'let a = #"""
  {"n": "x"}
  """#
let base = 1
@@ TODO later'
case_of "a six-line Parameters list passes" a.swift pass '@@@ Does a thing.
@@@
@@@ - Parameters:
@@@   - one: The first value, which is long
@@@     and continues here.
@@@   - two: The second.
@@@   - three: The third.
@@@   - four: The fourth.
let base = 1'
case_of "a numbered list and a plain list pass" a.swift pass '@@@ - One
@@@ - Two
@@@ 1. Three
@@@ 2. Four
@@@ - Five
@@@ - Six
let base = 1'
case_of "a fenced six-line block passes" a.swift pass '@@@ Example:
@@@ ```swift
@@@ let a = 1
@@@ let b = 2
@@@ let c = 3
@@@ let d = 4
@@@ let e = 5
@@@ let f = 6
@@@ ```
let base = 1'
case_of "a four-line DocC paragraph passes" a.swift pass '@@@ One.
@@@ Two.
@@@ Three.
@@@ Four.
let base = 1'
case_of "two short paragraphs split by an empty line pass" a.swift pass '@@@ One.
@@@ Two.
@@@ Three.
@@@
@@@ Four.
@@@ Five.
@@@ Six.
let base = 1'
case_of "a five-line DocC paragraph fails" a.swift a.swift:1 '@@@ One.
@@@ Two.
@@@ Three.
@@@ Four.
@@@ Five.
let base = 1'

put a.swift '@@@ One.
@@@ Two.
@@@ Three.
@@@ Four.
let base = 1'
commit paragraph
put a.swift '@@@ One.
@@@ Two.
@@@ Three.
@@@ Four.
@@@ Five.
let base = 1'
commit extend
check "adding one line to a four-line paragraph fails" "$(verdict)" a.swift:5

put a.swift '@@@ One.
@@@ Two.
@@@ Three.
@@@ Four.
let base = 1'
commit prose4
put a.swift '@@@ One.
@@@ Two.
@@@ Three.
@@@ Four.
@@@ Five.
let base = 1'
commit prose5
check "a five-line prose paragraph made by adding one line fails" "$(verdict)" a.swift:5

put a.swift '@@ TODO later, see #12, previously used to be
let base = 1'
commit old
put a.swift '@@ TODO later, see #12, previously used to be
let base = 2'
commit unrelated
check "the same text on an unchanged line passes" "$(verdict)" pass

put a.swift '@@@ One.
@@@ Two.
@@@ Three.
@@@ Four.
@@@ Five.
let base = 1'
commit long
put a.swift '@@@ One.
@@@ Two.
@@@ Three.
@@@ Four.
@@@ Five.
let base = 2'
commit unrelated-long
check "an unchanged five-line paragraph passes" "$(verdict)" pass

for path in Sources/MarfaTypes/T.swift Sources/MarfaAPI/Generated/C.swift Sources/MarfaCore/G.swift \
  Sources/MarfaIcons/LucideIconSet.swift Sources/MarfaBrandIcons/SimpleIconsIconSet.swift \
  README.md .claude/notes.sh .codex/rules.sh; do
  case_of "the excluded path ${path} passes" "${path}" pass '@@ TODO #12 previously
let base = 1'
done

put old.swift '@@ TODO #12
let base = 1'
commit before-move
git -C "${repo}" mv old.swift new.swift
commit move
check "a moved file passes" "$(verdict)" pass

put data.json '{"a": "// TODO #1"}'
commit json
check "a file of another kind passes" "$(verdict)" pass

out="$(cd "${repo}" && BASE="$(git rev-parse HEAD~1)" HEAD=0123456789abcdef0123456789abcdef01234567 "${check_comments}" 2>&1)" && unread=0 || unread=1
check "a diff that cannot be read fails and says so" "${unread}:${out}" \
  "1:check-comments: cannot read the diff from $(git -C "${repo}" rev-parse HEAD~1) to 0123456789abcdef0123456789abcdef01234567, so no added line was checked."

none="check-comments: no base commit, so no added line was checked."
out="$(cd "${repo}" && BASE=0000000000000000000000000000000000000000 HEAD="$(git rev-parse HEAD)" "${check_comments}" 2>&1)"
check "a base of zeros checks nothing and says so" "${out}" "${none}"
out="$(cd "${repo}" && env -u BASE HEAD="$(git rev-parse HEAD)" "${check_comments}" 2>&1)"
check "an unset base checks nothing and says so" "${out}" "${none}"

put m.swift 'let a = 1'
commit message-base
put m.swift 'let a = 1
@@ TODO'
commit message
check "the message names file, line, reason and the fix" "$(run_check || true)" \
  '::error file=m.swift,line=2::This comment holds a TODO or FIXME. Put the reason in the pull request or an issue, or delete the comment.'

out="$( (cd "${repo}" && HEAD="$(git rev-parse HEAD)" "${check_comments}" --all 2>&1; true) | sed -n 's/^::error file=\([^,]*\),line=\([0-9]*\)::.*/\1:\2/p' | tr '\n' ' ')"
check "--all counts the lines that are not new" "${out}" "a.mjs:2 a.swift:1 a.yml:2 m.swift:2 new.swift:1 "

# The repository's own scripts and workflows, at HEAD, hold no banned comment.
own="$( (cd "${root}" && HEAD=HEAD "${check_comments}" --all 2>&1; true) | sed -n 's/^::error file=\(scripts\/[^,]*\|\.github\/[^,]*\),line=\([0-9]*\)::.*/\1:\2/p' | tr '\n' ' ')"
check "scripts/ and .github/ at HEAD hold no finding" "${own}" ""

exit "${failed}"
