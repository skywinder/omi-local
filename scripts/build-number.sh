#!/usr/bin/env bash
set -euo pipefail
umask 077

valid_number() {
  [[ "$1" =~ ^[1-9][0-9]{0,9}$ ]] && (( $1 < 2100000000 ))
}

if [[ "${1:-}" == --locked ]]; then
  state=$2
  number=$3
  counter="$state/build-number"
  if [[ -e "$counter" || -L "$counter" ]]; then
    [[ -f "$counter" && ! -L "$counter" ]] || exit 1
    previous=$(cat "$counter")
    valid_number "$previous" || exit 1
    if (( previous > number )); then number=$previous; fi
  fi
  number=$((number + 1))
  valid_number "$number" || exit 1
  pending=$(mktemp "$state/.build-number.XXXXXX")
  trap 'rm -f "$pending"' EXIT
  printf '%s\n' "$number" > "$pending"
  mv -f "$pending" "$counter"
  printf '%s\n' "$number"
  exit
fi

floor=${1:-1000}
valid_number "$floor" || { echo 'Invalid build number floor.' >&2; exit 1; }
state=${OMI_BUILD_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/omiloc}
mkdir -p "$state"
lock="$state/build-number.lock"
[[ ! -L "$lock" ]] || exit 1
if command -v flock >/dev/null 2>&1; then
  exec flock -x "$lock" "$BASH" "$0" --locked "$state" "$floor"
fi
if command -v lockf >/dev/null 2>&1; then
  exec lockf -k "$lock" "$BASH" "$0" --locked "$state" "$floor"
fi
echo 'Build numbering requires flock or lockf.' >&2
exit 1
