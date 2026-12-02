#!/usr/bin/env bash
# Scan the repository for identifiers that cannot be listed in it: provider
# names, production targets, real addresses (detailed design 9.1, 11). Run it
# before pushing, with a list kept outside the repository, one fixed string per
# line; empty lines and lines starting with # are ignored. Matching ignores
# case. Only locations are printed, never the matched text.
#
#   bash tests/privacy-local.sh /path/outside/the/repository/private-list.txt

set -Eeuo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

fail() {
  printf '[x] %s\n' "$*" >&2
  exit 1
}

[ "$#" -eq 1 ] || fail 'usage: bash tests/privacy-local.sh <private list>'
list="$(readlink -f -- "$1")" || fail "cannot resolve $1"
[ -f "$list" ] && [ -r "$list" ] || fail "cannot read $1"
case "$list" in
  "$(pwd -P)"/*) fail 'the private list must be outside the repository' ;;
esac
patterns="$(mktemp)"
trap 'rm -f -- "$patterns"' EXIT
# A list saved with CRLF would keep \r in every pattern and match nothing.
tr -d '\r' <"$list" | grep -vE '^[[:space:]]*(#|$)' >"$patterns" || fail 'the private list has no entries'

found=0
# grep exits 1 when nothing matches and 2 or more on an error; Git for
# Windows' grep 3.0, for one, aborts whenever -i and -F are combined. An error
# stops the scan: taken as "no match", it would pass files never read.
grep_failed() {
  fail "grep failed with status $1 on $2; the scan is not valid on this host"
}

# Working tree: tracked files and new files not yet added. The matched text
# stays in memory; only line numbers are printed.
while IFS= read -r -d '' file; do
  [ -f "$file" ] || continue
  rc=0
  lines="$(grep -niIF -f "$patterns" -- "$file")" || rc=$?
  case "$rc" in
    0)
      printf '[x] %s: line %s\n' "$file" "$(cut -d: -f1 <<<"$lines" | tr '\n' ' ')"
      found=1
      ;;
    1) ;;
    *) grep_failed "$rc" "$file" ;;
  esac
done < <(git ls-files -co --exclude-standard -z)

# History: every commit reachable from a ref is pushed with it. Messages and
# changes are scanned; only commit IDs are printed.
# The text is read whole first: grep -q stopping early would kill git show with
# SIGPIPE, and pipefail would turn a match into a miss (detailed design 8).
while IFS= read -r commit; do
  text="$(git show --format='%B' --no-color "$commit")"
  rc=0
  grep -qiF -f "$patterns" <<<"$text" || rc=$?
  case "$rc" in
    0)
      printf '[x] commit %s\n' "$commit"
      found=1
      ;;
    1) ;;
    *) grep_failed "$rc" "commit $commit" ;;
  esac
done < <(git rev-list --all)

[ "$found" -eq 0 ] || fail 'entries of the private list appear above'
printf '[+] no entry of the private list in the working tree or the history\n'
