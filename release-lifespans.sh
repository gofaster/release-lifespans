#!/bin/sh
# List each release of a GitHub repo with its release date and how many hours
# it was live (its lifespan) before the next release, then summarise.
#
# Usage: ./release-lifespans.sh [--csv | --chart] [owner/repo]
#   --csv   Print the per-release rows as CSV (no summary), for spreadsheets etc.
#           Columns: version,released_utc,lifespan_hours,is_latest
#   --chart Show a bar chart of lifespans instead of the table, then the summary.
# Needs: jq, and either gh (authenticated) or curl.
set -eu

usage() { sed -n '2,9s/^# \{0,1\}//p' "$0"; }

CSV=0
CHART=0
REPO=""
while [ $# -gt 0 ]; do
  case $1 in
    --csv) CSV=1 ;;
    --chart) CHART=1 ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) [ -n "$REPO" ] && { echo "Only one repo may be given" >&2; exit 2; }; REPO=$1 ;;
  esac
  shift
done
REPO="${REPO:-TrunkRecorder/trunk-recorder-pro}"
[ "$CSV" -eq 1 ] && [ "$CHART" -eq 1 ] && { echo "--csv and --chart can't be used together" >&2; exit 2; }

fetch_releases() {
  if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    gh api --paginate "repos/$REPO/releases?per_page=100"
  else
    page=1
    while :; do
      out=$(curl -fsSL "https://api.github.com/repos/$REPO/releases?per_page=100&page=$page")
      [ "$(printf '%s\n' "$out" | jq 'length')" -eq 0 ] && break
      printf '%s\n' "$out"
      page=$((page + 1))
    done
  fi
}

# Published, non-draft releases as "epoch<TAB>tag<TAB>iso-date", oldest first.
rows=$(
  fetch_releases |
    jq -r '.[] | select(.draft | not) | select(.published_at != null)
           | [(.published_at | fromdateiso8601), .tag_name, .published_at] | @tsv' |
    sort -n
)

if [ -z "$rows" ]; then
  echo "No releases found for $REPO" >&2
  exit 1
fi

now=$(jq -n 'now | floor')

# Append when each release's lifespan ended (the next release, or now for the
# latest) and whether it's the latest, giving tab-separated rows of:
# epoch, tag, iso-date, end-epoch, latest (0 or 1).
rows=$(printf '%s\n' "$rows" | awk -F'\t' -v OFS='\t' -v now="$now" '
  NR > 1 { print prev, $1, 0 }
  { prev = $0 }
  END { print prev, now, 1 }')
n=$(printf '%s\n' "$rows" | awk 'END { print NR }')

if [ "$CSV" -eq 1 ]; then
  echo "version,released_utc,lifespan_hours,is_latest"
  printf '%s\n' "$rows" | awk -F'\t' '{
    tag = $2
    gsub(/"/, "\"\"", tag)
    printf "\"%s\",%s,%.1f,%s\n", tag, $3, ($4 - $1) / 3600, ($5 ? "true" : "false")
  }'
  exit 0
fi

# Horizontal bar chart, one bar per release, oldest at the top.
# Bars are drawn in eighth-blocks for resolution; the latest release (still
# growing) uses a shaded bar so it's distinguished by texture, not colour.
# Only the shortest, longest and latest bars carry a value label; the axis
# underneath is ticked in days.
draw_chart() {
  cols=${COLUMNS:-$(tput cols 2>/dev/null || echo 80)}
  printf '%s\n' "$rows" | awk -F'\t' -v cols="$cols" '
    function rep(c, k,   s) { s = ""; while (k-- > 0) s = s c; return s }
    function bar(h, full, shade,   u, w, r) {
      u = h / maxh * width * 8                    # length in eighths of a cell
      w = int(u / 8); r = int(u - w * 8 + 0.5)
      if (r == 8) { w++; r = 0 }
      if (shade) return rep("░", w + (r >= 4))
      return rep("█", w) (r ? part[r] : "") (w == 0 && r == 0 ? "▏" : "")
    }
    {
      tag[NR] = $2; h[NR] = ($4 - $1) / 3600; latest[NR] = $5
      if (length($2) > lw) lw = length($2)
      if (h[NR] > maxh) maxh = h[NR]
      if (!$5 && (minh == "" || h[NR] < minh)) { minh = h[NR]; mini = NR }
    }
    END {
      split("▏ ▎ ▍ ▌ ▋ ▊ ▉", part, " ")
      for (i = 1; i <= NR; i++) if (h[i] == maxh) maxi = i
      width = cols - lw - 3 - 30                  # room for the longest annotation
      if (width < 20) width = 20
      step = 24; while (maxh / step > width / 8) step += 24   # tick every N days
      maxh = (int(maxh / step) + 1) * step        # round the scale up to a tick

      printf "Release lifespans in hours (█ completed, ░ latest, still current)\n\n"
      for (i = 1; i <= NR; i++) {
        note = ""
        if (i == maxi) note = "longest"
        if (i == mini) note = "shortest"
        if (latest[i]) note = (note ? note ", " : "") "latest, still current"
        b = bar(h[i], 1, latest[i])
        printf "%" lw "s │%s", tag[i], b
        if (note) printf " %.1f h (%s)", h[i], note
        printf "\n"
      }
      # Axis: a rule with ticks, then labels in hours under each tick. Built
      # cell by cell, since some awks count bytes, not characters, in substr().
      for (x = 0; x <= width; x++) cell[x] = "─"
      labels = rep(" ", width + 8)              # ASCII only, so substr is safe
      for (t = 0; t <= maxh; t += step) {
        x = int(t / maxh * width + 0.5)
        cell[x] = "┬"
        lab = t "h"
        labels = substr(labels, 1, x) lab substr(labels, x + 1 + length(lab))
      }
      axis = ""; for (x = 0; x <= width; x++) axis = axis cell[x]
      printf "%" lw "s └%s\n", "", axis
      printf "%" lw "s  %s\n", "", labels
    }'
}

if [ "$CHART" -eq 1 ]; then
  draw_chart
fi

min_h="" max_h="" min_tag="" max_tag="" first_ts="" last_ts=""
tab=$(printf '\t')

if [ "$CHART" -eq 0 ]; then
  printf '%-10s  %-20s  %14s\n' "Version" "Released (UTC)" "Lifespan (hrs)"
  printf '%-10s  %-20s  %14s\n' "-------" "--------------" "--------------"
fi

# Fed by a here-document, not a pipe, so the variables set here outlive the loop.
while IFS="$tab" read -r ts tag iso end latest; do
  time=${iso#*T}
  date_str="${iso%T*} ${time%:*}"
  hours=$(awk -v a="$ts" -v b="$end" 'BEGIN { printf "%.1f", (b - a) / 3600 }')
  first_ts=${first_ts:-$ts}
  last_ts=$ts

  if [ "$latest" -eq 0 ]; then
    [ "$CHART" -eq 1 ] || printf '%-10s  %-20s  %14s\n' "$tag" "$date_str" "$hours"

    if [ -z "$min_h" ] || awk -v h="$hours" -v m="$min_h" 'BEGIN { exit !(h < m) }'; then
      min_h=$hours min_tag=$tag
    fi
    if [ -z "$max_h" ] || awk -v h="$hours" -v m="$max_h" 'BEGIN { exit !(h > m) }'; then
      max_h=$hours max_tag=$tag
    fi
  else
    # Latest release: no successor yet, so show its lifespan so far.
    # It counts toward the longest lifespan, but not the shortest (it's still growing).
    if [ -z "$max_h" ] || awk -v h="$hours" -v m="$max_h" 'BEGIN { exit !(h > m) }'; then
      max_h=$hours max_tag="$tag, still current"
    fi
    [ "$CHART" -eq 1 ] || printf '%-10s  %-20s  %14s  (latest, still current)\n' "$tag" "$date_str" "$hours"
  fi
done <<EOF
$rows
EOF

echo
echo "Summary for $REPO"
echo "  Report produced:    $(jq -nr --argjson t "$now" '$t | strftime("%Y-%m-%d %H:%M:%S UTC")')"
echo "  Total releases:     $n"
if [ "$n" -gt 1 ]; then
  avg=$(awk -v a="$first_ts" -v b="$last_ts" -v k="$((n - 1))" 'BEGIN { printf "%.1f", (b - a) / 3600 / k }')
  [ -n "$min_tag" ] && echo "  Shortest lifespan:  $min_tag ($min_h hours)"
  echo "  Longest lifespan:   $max_tag ($max_h hours)"
  echo "  Average lifespan:   $avg hours (completed releases)"
  echo "  (Longest includes the latest release's lifespan so far; shortest and average do not.)"
fi
