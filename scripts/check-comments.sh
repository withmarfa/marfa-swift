#!/usr/bin/env bash
# Fails when a line a change adds carries a comment of a kind the repository's comment rule bans.
#
#   BASE=<commit> HEAD=<commit> scripts/check-comments.sh   # in CI: the lines added from BASE to HEAD
#   scripts/check-comments.sh --all                         # every line of the checked files counts as added
#
# Banned: our own issue or pull request numbers, the two upper-case markers for work left undone, the two
# phrases for what the code did before, and a DocC paragraph of more than four `///` lines. The cases are
# in `check-comments.test.sh`. A phrase such as "no longer" is not banned: it often states current behavior.
# Generated sources, Markdown and agent files are not checked.
set -euo pipefail

limit=4
suffix="Put the reason in the pull request or an issue, or delete the comment."

# awk program for one file: -v kind=swift|sh|yml|js, -v path=<path>, -v added=all or ",3,4,9,".
read -r -d '' program <<'AWK' || true
function is_added(n) { return added == "all" || index(added, "," n ",") > 0 }

# Each finder returns the column where a comment starts, or 0, and carries string state across lines.
function swift_find(line,   i, n, c) {
  n = length(line); i = 1
  while (i <= n) {
    c = substr(line, i, 1)
    if (ml) {
      if (substr(line, i, 3) == "\"\"\"") { ml = 0; i += 3 } else if (c == "\\") i += 2; else i++
      continue
    }
    if (str) {
      if (raw) { if (substr(line, i, 2) == "\"#") { str = 0; raw = 0; i += 2 } else i++; continue }
      if (c == "\\") { i += 2; continue }
      if (c == "\"") str = 0
      i++; continue
    }
    if (substr(line, i, 3) == "\"\"\"") { ml = 1; i += 3; continue }
    if (substr(line, i, 2) == "#\"") { str = 1; raw = 1; i += 2; continue }
    if (c == "\"") { str = 1; i++; continue }
    if (substr(line, i, 2) == "//") return i
    i++
  }
  if (!ml) { str = 0; raw = 0 }
  return 0
}

function sh_find(line,   i, n, c) {
  n = length(line); i = 1
  while (i <= n) {
    c = substr(line, i, 1)
    if (q == "'") {
      if (c == "'") q = ""
      else if (ansi && c == "\\") i++
      i++; continue
    }
    if (q == "\"") {
      if (c == "\\") { i += 2; continue }
      if (c == "\"") q = ""
      i++; continue
    }
    if (c == "\\") { i += 2; continue }
    if (c == "'") { q = "'"; ansi = (i > 1 && substr(line, i - 1, 1) == "$"); i++; continue }
    if (c == "\"") { q = "\""; i++; continue }
    if (c == "#" && (i == 1 || substr(line, i - 1, 1) ~ /[ \t]/)) return i
    i++
  }
  if (kind == "yml") q = ""
  return 0
}

function js_find(line,   i, n, c) {
  n = length(line); i = 1
  while (i <= n) {
    c = substr(line, i, 1)
    if (tpl) {
      if (c == "\\") { i += 2; continue }
      if (c == "`") tpl = 0
      i++; continue
    }
    if (q != "") {
      if (c == "\\") { i += 2; continue }
      if (c == q) q = ""
      i++; continue
    }
    if (c == "\\") { i += 2; continue }
    if (c == "`") { tpl = 1; i++; continue }
    if (c == "\"" || c == "'") { q = c; i++; continue }
    if (c == "/" && substr(line, i + 1, 1) == "/") return i
    i++
  }
  q = ""
  return 0
}

function report(n, reason) {
  printf "::error file=%s,line=%d::%s %s\n", path, n, reason, suffix
  found = 1
}

function end_paragraph() {
  if (plen > limit && pfirst > 0)
    report(pfirst, "This DocC paragraph is " plen " lines long, and the most it may be is " limit ".")
  plen = 0; pfirst = 0
}

{
  line = $0
  if (hd != "") {
    s = line; sub(/^[ \t]+/, "", s)
    if (s == hd) hd = ""
    next
  }
  if (kind == "swift") ci = swift_find(line)
  else if (kind == "js") ci = js_find(line)
  else ci = sh_find(line)

  code = ci > 0 ? substr(line, 1, ci - 1) : line
  if (kind == "sh" || kind == "yml") {
    if (match(code, /<<-?[ \t]*["']?[A-Za-z_][A-Za-z0-9_]*["']?/) && (RSTART == 1 || substr(code, RSTART - 1, 1) != "<")) {
      word = substr(code, RSTART, RLENGTH); sub(/^<<-?[ \t]*["']?/, "", word); sub(/["']$/, "", word)
      hd = word
    }
  }

  if (ci > 0 && is_added(NR)) {
    text = substr(line, ci)
    sub(/^(\/+|#+)/, "", text)
    lower = tolower(text)
    if (text ~ /(^|[^A-Za-z0-9_.\/-])#[0-9][0-9]?[0-9]?[0-9]?[0-9]?([^0-9A-Za-z_]|$)/ ||
        text ~ /withmarfa\/[A-Za-z0-9._-]+#[0-9]/ ||
        text ~ /github\.com\/withmarfa\/[^ ]*\/(issues|pull)\/[0-9]/)
      report(NR, "This comment names one of our issues or pull requests.")
    else if (text ~ /(^|[^A-Za-z0-9_])(TODO|FIXME)([^A-Za-z0-9_]|$)/)
      report(NR, "This comment holds a TODO or FIXME.")
    else if (lower ~ /(^|[^a-z])(previously|used to be)([^a-z]|$)/)
      report(NR, "This comment says what the code did before.")
  }

  if (kind == "swift") {
    if (ci > 0 && substr(line, ci, 3) == "///" && substr(line, 1, ci - 1) ~ /^[ \t]*$/) {
      body = substr(line, ci + 3); gsub(/[ \t]/, "", body)
      if (body == "") end_paragraph()
      else {
        plen++
        if (pfirst == 0 && is_added(NR)) pfirst = NR
      }
    } else end_paragraph()
  }
}

END {
  end_paragraph()
  exit found ? 1 : 0
}
AWK

kind_of() {
  case "$1" in
    *.swift) echo swift ;;
    *.sh | *.bash) echo sh ;;
    *.yml | *.yaml) echo yml ;;
    *.mjs | *.js | *.cjs) echo js ;;
    *) return 1 ;;
  esac
}

checked() {
  case "$1" in
    Sources/MarfaTypes/* | Sources/MarfaAPI/Generated/* | Sources/MarfaCore/*) return 1 ;;
    Sources/MarfaIcons/LucideIconSet.swift | Sources/MarfaBrandIcons/SimpleIconsIconSet.swift) return 1 ;;
    *.md | .claude/* | .codex/*) return 1 ;;
  esac
  kind_of "$1" >/dev/null
}

# Prints "<path><TAB>,<line>,<line>,": the lines each file gains from base to head.
added_lines() {
  git -c core.quotePath=false diff -U0 --no-color "$1...$2" -- 2>/dev/null ||
    git -c core.quotePath=false diff -U0 --no-color "$1" "$2" --
}

group_added() {
  awk '
    function flush() { if (path != "" && lines != "") print path "\t," lines; lines = "" }
    !hunk && /^\+\+\+ / && prev ~ /^--- / {
      flush()
      path = $0; sub(/^\+\+\+ /, "", path); sub(/\t.*$/, "", path)
      if (path == "/dev/null") path = ""; else sub(/^b\//, "", path)
      prev = $0; next
    }
    !hunk && /^@@ / {
      split($2, o, ","); split($3, a, ",")
      oldn = o[2] == "" ? 1 : o[2] + 0; newn = a[2] == "" ? 1 : a[2] + 0
      start = substr(a[1], 2) + 0
      for (i = 0; i < newn && path != ""; i++) lines = lines (start + i) ","
      hunk = oldn + newn > 0
      prev = $0; next
    }
    hunk {
      if (/^-/) oldn--; else if (/^\+/) newn--
      if (oldn <= 0 && newn <= 0) hunk = 0
    }
    { prev = $0 }
    END { flush() }'
}

status=0
scan() {
  local path="$1" added="$2" kind
  kind="$(kind_of "${path}")"
  git show "${head}:${path}" 2>/dev/null |
    awk -v kind="${kind}" -v path="${path}" -v added="${added}" -v limit="${limit}" -v suffix="${suffix}" "${program}" || status=1
}

head="${HEAD:-HEAD}"

if [[ "${1:-}" == "--all" ]]; then
  while IFS= read -r -d '' path; do
    checked "${path}" && scan "${path}" all
  done < <(git ls-tree -r -z --name-only "${head}")
else
  base="${BASE:-}"
  if [[ -z "${base}" || "${base}" =~ ^0+$ ]]; then
    echo "check-comments: no base commit, so no added line was checked."
    exit 0
  fi
  if ! git cat-file -e "${base}^{commit}" 2>/dev/null; then
    git fetch --quiet --no-tags --depth=1 origin "${base}" 2>/dev/null || true
  fi
  if ! git cat-file -e "${base}^{commit}" 2>/dev/null; then
    echo "check-comments: the base commit ${base} is not available, so no added line was checked."
    exit 0
  fi
  while IFS=$'\t' read -r path added; do
    checked "${path}" && scan "${path}" "${added}"
  done < <(added_lines "${base}" "${head}" | group_added)
fi

exit "${status}"
