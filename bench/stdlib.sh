#!/usr/bin/env bash
# Time each standard library method in bench/stdlib.fola under Fola and Ruby,
# or check each one for memory that grows with use.
#
# Usage: bench/stdlib.sh [options] [case ...]
#   -f PATH   Fola binary (default: zig-out/bin/fola; build it with
#             `zig build -Doptimize=ReleaseFast` for meaningful numbers)
#   -r PATH   Ruby binary (default: ruby)
#   -n N      Calls per case (default: 20000)
#   -l        Leak check instead of timing: run each case alone with N and
#             10*N calls and compare peak RSS and the heap left live after
#             the last collection (needs GNU time at /usr/bin/time)
#
# Cases are named as in bench/stdlib.fola ("Array#sort 1000"); with none
# given, all of them run. Timing prints ns per call for each runtime and
# their ratio, and marks with `!` the cases whose ratio is more than twice
# that of `empty block` (the loop and block call every case pays): those are
# the methods to look at first. The leak check marks with `LEAK` a case
# whose peak RSS or live heap grows by more than 8 MiB with the extra calls.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(dirname "$here")"
script="$here/stdlib.fola"
fola="$root/zig-out/bin/fola"
ruby="ruby"
iter=20000
leak=0

while getopts "f:r:n:lh" opt; do
  case "$opt" in
    f) fola="$OPTARG" ;;
    r) ruby="$OPTARG" ;;
    n) iter="$OPTARG" ;;
    l) leak=1 ;;
    h) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) exit 2 ;;
  esac
done
shift $((OPTIND - 1))

[ -x "$fola" ] || { echo "error: Fola binary not found at $fola (run zig build)" >&2; exit 1; }

if [ $# -gt 0 ]; then
  cases=("$@")
else
  mapfile -t cases < <(sed -n 's/^bench("\([^"]*\)").*/\1/p' "$script")
fi

if [ "$leak" = 1 ]; then
  [ -x /usr/bin/time ] || { echo "error: the leak check needs GNU time at /usr/bin/time" >&2; exit 1; }
  tmp="$(mktemp)"
  trap 'rm -f "$tmp"' EXIT
  # Peak RSS (KiB) and live heap after the last collection (KiB, -1 when no
  # collection ran) for one case at `$1` calls.
  measure() {
    FOLA_GC_STATS=1 /usr/bin/time -o "$tmp" -f '%M' "$fola" run "$script" "$1" "$2" 2>&1 >/dev/null |
      awk '/^gc:/ { for (i = 1; i <= NF; i++) if ($(i + 1) == "MiB" && $(i + 2) == "live") { printf "%d", $i * 1024; f = 1 } } END { if (!f) printf "-1" }'
    printf ' %s\n' "$(tail -n 1 "$tmp")"
  }
  printf "%-24s %12s %12s %12s %12s\n" "case" "rss_${iter}" "rss_$((iter * 10))" "live_${iter}" "live_$((iter * 10))"
  status=0
  for c in "${cases[@]}"; do
    read -r live1 rss1 < <(measure "$iter" "$c")
    read -r live2 rss2 < <(measure "$((iter * 10))" "$c")
    mark=""
    if [ $((rss2 - rss1)) -gt 8192 ] || [ $((live2 - live1)) -gt 8192 ]; then mark="LEAK"; status=1; fi
    kib() { if [ "$1" -lt 0 ]; then echo "-"; else awk -v k="$1" 'BEGIN { printf "%.1f MiB", k / 1024 }'; fi; }
    printf "%-24s %12s %12s %12s %12s %s\n" "$c" "$(kib "$rss1")" "$(kib "$rss2")" "$(kib "$live1")" "$(kib "$live2")" "$mark"
  done
  exit "$status"
fi

command -v "$ruby" >/dev/null || { echo "error: ruby not found" >&2; exit 1; }

# One run per runtime; each prints "<name> <ns>" lines.
run_all() {
  local runtime=("$@")
  if [ "${#selected[@]}" -eq 0 ]; then
    "${runtime[@]}" "$script" "$iter"
  else
    "${runtime[@]}" "$script" "$iter" "empty block"
    for c in "${selected[@]}"; do "${runtime[@]}" "$script" "$iter" "$c"; done
  fi
}
selected=()
[ $# -gt 0 ] && selected=("$@")

ruby_out="$(run_all "$ruby")"
fola_out="$(run_all "$fola" run)"

echo "ns per call, $iter calls per case. Ruby: $("$ruby" -v)"
awk -v ruby_out="$ruby_out" '
  function split_line(line, parts,    n) {
    n = split(line, parts, " ")
    parts["ns"] = parts[n]
    sub(/ [^ ]*$/, "", line)
    parts["name"] = line
  }
  BEGIN {
    n = split(ruby_out, lines, "\n")
    for (i = 1; i <= n; i++) { split_line(lines[i], p); ruby[p["name"]] = p["ns"] }
    printf "%-24s %10s %10s %9s\n", "case", "ruby_ns", "fola_ns", "fola/ruby"
  }
  {
    split_line($0, p)
    r = ruby[p["name"]]
    ratio = (r > 0) ? p["ns"] / r : 0
    if (p["name"] == "empty block") base = ratio
    mark = (base > 0 && ratio > 2 * base) ? " !" : ""
    printf "%-24s %10d %10d %8.1fx%s\n", p["name"], r, p["ns"], ratio, mark
  }
' <<<"$fola_out"
