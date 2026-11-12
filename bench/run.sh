#!/usr/bin/env bash
# Compare Fola against Ruby on the benchmark scripts in this directory.
#
# Usage: bench/run.sh [options] [benchmark ...]
#   -f PATH   Fola binary (default: zig-out/bin/fola; build it with
#             `zig build -Doptimize=ReleaseFast` for meaningful numbers)
#   -r PATH   Ruby binary (default: ruby)
#   -n N      Runs per benchmark; the best time is reported (default: 3)
#   -y        Also time Ruby with --yjit
#   -m        Also report Fola's peak memory (needs GNU time at /usr/bin/time)
#
# Each benchmark's output is checked against Ruby's before timing, so a
# mismatch is reported instead of a misleading time.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(dirname "$here")"
fola="$root/zig-out/bin/fola"
ruby="ruby"
runs=3
yjit=0
mem=0

while getopts "f:r:n:ymh" opt; do
  case "$opt" in
    f) fola="$OPTARG" ;;
    r) ruby="$OPTARG" ;;
    n) runs="$OPTARG" ;;
    y) yjit=1 ;;
    m) mem=1 ;;
    h) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) exit 2 ;;
  esac
done
shift $((OPTIND - 1))

[ -x "$fola" ] || { echo "error: Fola binary not found at $fola (run zig build)" >&2; exit 1; }
command -v "$ruby" >/dev/null || { echo "error: ruby not found" >&2; exit 1; }

if [ $# -gt 0 ]; then
  benches=("$@")
else
  benches=()
  for f in "$here"/*.fola; do
    b="$(basename "$f" .fola)"
    # stdlib.fola is driven by bench/stdlib.sh, not this script.
    [ "$b" = stdlib ] && continue
    benches+=("$b")
  done
fi

# Best wall-clock time in milliseconds over $runs runs of the given command.
best_ms() {
  local best=""
  for _ in $(seq "$runs"); do
    local start end ms
    start=$(date +%s%N)
    "$@" >/dev/null 2>&1 || { echo "FAIL"; return; }
    end=$(date +%s%N)
    ms=$(( (end - start) / 1000000 ))
    if [ -z "$best" ] || [ "$ms" -lt "$best" ]; then best=$ms; fi
  done
  echo "$best"
}

ratio() { awk -v a="$1" -v b="$2" 'BEGIN { if (b > 0) printf "%.1fx", a / b; else print "-" }'; }

empty="$(mktemp --suffix=.fola)"
trap 'rm -f "$empty" "$empty.mem"' EXIT
echo "Startup (empty script): ruby $(best_ms "$ruby" "$empty") ms, fola $(best_ms "$fola" run "$empty") ms"
echo "Best of $runs runs. Ruby: $("$ruby" -v)"
echo

header="%-10s %10s"
cols=("bench" "ruby_ms")
[ "$yjit" = 1 ] && { header+=" %10s"; cols+=("yjit_ms"); }
header+=" %10s %9s"
cols+=("fola_ms" "fola/ruby")
[ "$yjit" = 1 ] && { header+=" %9s"; cols+=("fola/yjit"); }
[ "$mem" = 1 ] && { header+=" %12s"; cols+=("fola_peak"); }
# shellcheck disable=SC2059
printf "$header\n" "${cols[@]}"

status=0
for b in "${benches[@]}"; do
  file="$here/$b.fola"
  [ -f "$file" ] || { echo "$b: no such benchmark ($file)" >&2; status=1; continue; }

  expected="$("$ruby" "$file" 2>&1 | tail -n 1)"
  actual="$("$fola" run "$file" 2>&1 | tail -n 1 || true)"
  if [ "$expected" != "$actual" ]; then
    printf "%-10s MISMATCH: ruby=%s fola=%s\n" "$b" "$expected" "$actual"
    status=1
    continue
  fi

  r=$(best_ms "$ruby" "$file")
  f=$(best_ms "$fola" run "$file")
  row=("$b" "$r")
  if [ "$yjit" = 1 ]; then y=$(best_ms "$ruby" --yjit "$file"); row+=("$y"); fi
  row+=("$f" "$(ratio "$f" "$r")")
  [ "$yjit" = 1 ] && row+=("$(ratio "$f" "$y")")
  if [ "$mem" = 1 ]; then
    /usr/bin/time -o "$empty.mem" -f '%M' "$fola" run "$file" >/dev/null 2>&1
    row+=("$(( $(tail -n 1 "$empty.mem") / 1024 )) MB")
  fi
  # shellcheck disable=SC2059
  printf "$header\n" "${row[@]}"
done
exit "$status"
