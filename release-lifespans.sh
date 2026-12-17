#!/bin/sh
# List each release of a GitHub repo with its release date and how many hours
# it was live (its lifespan) before the next release, then summarise.
#
# Usage: ./release-lifespans.sh [--csv | --chart [--log | --linear]] [owner/repo]
#   --csv   Print the per-release rows as CSV (no summary), for spreadsheets etc.
#           Columns: version,released_utc,lifespan_hours,is_latest
#   --chart Show a bar chart of lifespans instead of the table, then the summary.
#           The scale is linear, or logarithmic when the longest lifespan is
#           over 20 times the median; --log or --linear forces one.
# Needs: jq, and either gh (authenticated) or curl.
set -eu

usage() { sed -n '2,11s/^# \{0,1\}//p' "$0"; }

CSV=0
CHART=0
SCALE=""   # empty: chosen from the data
REPO=""
while [ $# -gt 0 ]; do
  case $1 in
    --csv) CSV=1 ;;
    --chart) CHART=1 ;;
    --log|--linear)
      [ -n "$SCALE" ] && [ "$SCALE" != "${1#--}" ] && { echo "--log and --linear can't be used together" >&2; exit 2; }
      SCALE=${1#--} ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) [ -n "$REPO" ] && { echo "Only one repo may be given" >&2; exit 2; }; REPO=$1 ;;
  esac
  shift
done
REPO="${REPO:-TrunkRecorder/trunk-recorder-pro}"
[ "$CSV" -eq 1 ] && [ "$CHART" -eq 1 ] && { echo "--csv and --chart can't be used together" >&2; exit 2; }
[ "$CHART" -eq 0 ] && [ -n "$SCALE" ] && { echo "--log and --linear need --chart" >&2; exit 2; }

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
# latest), whether it's the latest, and its lifespan in hours, giving
# tab-separated rows of: epoch, tag, iso-date, end-epoch, latest (0 or 1), hours.
rows=$(printf '%s\n' "$rows" | awk -F'\t' -v OFS='\t' -v now="$now" '
  function row(end, latest) { print prev, end, latest, sprintf("%.1f", (end - ts) / 3600) }
  NR > 1 { row($1, 0) }
  { prev = $0; ts = $1 }
  END { row(now, 1) }')
n=$(printf '%s\n' "$rows" | awk 'END { print NR }')

if [ "$CSV" -eq 1 ]; then
  echo "version,released_utc,lifespan_hours,is_latest"
  printf '%s\n' "$rows" | awk -F'\t' '{
    tag = $2
    gsub(/"/, "\"\"", tag)
    printf "\"%s\",%s,%s,%s\n", tag, $3, $6, ($5 ? "true" : "false")
  }'
  exit 0
fi

# Row numbers of the shortest and longest releases (the first of any tie), used
# by both the chart and the summary. Compares exact seconds, not rounded hours.
# The latest release counts toward the longest lifespan, but not the shortest
# (it's still growing), so mini is 0 if no release has completed.
read -r mini maxi <<EOF
$(printf '%s\n' "$rows" | awk -F'\t' '
  { s = $4 - $1 }
  NR == 1 || s > max { max = s; maxi = NR }
  !$5 && (!mini || s < min) { min = s; mini = NR }
  END { print mini + 0, maxi }')
EOF

# Horizontal bar chart, one bar per release, oldest at the top.
# Bars are drawn in eighth-blocks for resolution; the latest release (still
# growing) uses a shaded bar so it's distinguished by texture, not colour.
# Only the shortest, longest and latest bars carry a value label; the axis
# underneath is ticked in days, or on a log scale at 1-9 times each power of ten,
# so the uneven spacing shows that it isn't linear.
draw_chart() {
  cols=${COLUMNS:-$(tput cols 2>/dev/null || echo 80)}
  printf '%s\n' "$rows" | awk -F'\t' -v cols="$cols" -v scale="$SCALE" \
    -v mini="$mini" -v maxi="$maxi" '
    function rep(c, k,   s) { s = ""; while (k-- > 0) s = s c; return s }
    function log10(x) { return log(x) / log(10) }
    # Distance along the axis, in cells. The log axis starts at lo hours.
    function pos(h) {
      if (islog) return h > lo ? log10(h / lo) * decade : 0
      return h / top * width
    }
    # Set the scale for the current width, rounding its top up to a tick, and
    # report whether every annotated bar then fits in the terminal.
    function fits(   i) {
      if (islog) {
        step = 1; while (step * 10 <= maxh) step *= 10
        top = (int(maxh / step) + 1) * step       # 1-9 times a power of 10
        if (top < 10) top = 10
        decade = width / log10(top / lo)          # cells per power of 10
      } else {
        step = 24; while (maxh / step > width / 8) step += 24   # tick every N days
        top = (int(maxh / step) + 1) * step
      }
      for (i = 1; i <= NR; i++)
        if (note[i] && lw + 2 + int(pos(h[i])) + 1 + length(note[i]) > cols) return 0
      return 1
    }
    # Mark hour t on the axis, with a label under it unless lab is empty.
    function tick(t, mark, lab,   x) {
      x = int(pos(t) + 0.5)
      cell[x] = mark
      if (lab == "") return
      labels = substr(labels, 1, x) lab substr(labels, x + 1 + length(lab))
      free = x + length(lab) + 1                  # first column clear of this label
    }
    function median(a, k,   i, j, v) {            # sorts a[1..k] in place
      for (i = 2; i <= k; i++) {
        v = a[i]
        for (j = i - 1; j > 0 && a[j] > v; j--) a[j + 1] = a[j]
        a[j + 1] = v
      }
      return k % 2 ? a[(k + 1) / 2] : (a[k / 2] + a[k / 2 + 1]) / 2
    }
    function bar(h, full, shade,   u, w, r) {
      u = pos(h) * 8                              # length in eighths of a cell
      w = int(u / 8); r = int(u - w * 8 + 0.5)
      if (r == 8) { w++; r = 0 }
      if (shade) return rep("░", (islog && w == 0) ? 1 : w + (r >= 4))
      return rep("█", w) (r ? part[r] : "") (w == 0 && r == 0 ? "▏" : "")
    }
    {
      tag[NR] = $2; h[NR] = ($4 - $1) / 3600; latest[NR] = $5
      if (length($2) > lw) lw = length($2)
      if (h[NR] > maxh) maxh = h[NR]
      if (!$5) done[++nd] = h[NR]
    }
    END {
      split("▏ ▎ ▍ ▌ ▋ ▊ ▉", part, " ")
      for (i = 1; i <= NR; i++) {
        s = ""
        if (i == maxi) s = "longest"
        if (i == mini) s = "shortest"
        if (latest[i]) s = (s ? s ", " : "") "latest, still current"
        if (s) note[i] = sprintf(" %.1f h (%s)", h[i], s)
      }
      islog = (scale == "log")
      if (scale == "" && nd > 0 && maxh >= 10) islog = (maxh > 20 * median(done, nd))
      lo = (mini > 0 && h[mini] < 1) ? 0.1 : 1    # start of the log axis, in hours
      width = cols - lw - 3 - 30                  # room for most annotations
      if (width < 20) width = 20
      while (!fits() && width > 20) width--

      printf "Release lifespans in hours%s (█ completed, ░ latest, still current)\n\n", (islog ? ", log scale" : "")
      for (i = 1; i <= NR; i++)
        printf "%" lw "s │%s%s\n", tag[i], bar(h[i], 1, latest[i]), note[i]
      # Axis: a rule with ticks, then labels in hours under each tick. Built
      # cell by cell, since some awks count bytes, not characters, in substr().
      for (x = 0; x <= width; x++) cell[x] = "─"
      labels = rep(" ", width + 8)              # ASCII only, so substr is safe
      if (islog) {
        # Label the powers of 10 that fit; tick between them as room allows.
        for (t = lo; t <= top; t *= 10) {
          tick(t, "┼", int(pos(t) + 0.5) >= free ? t "h" : "")
          for (k = 2; k <= 9 && t * k <= top; k++)
            if (decade >= 10 || (decade >= 5 && (k == 2 || k == 5))) tick(t * k, "┬", "")
        }
      } else
        for (t = 0; t <= top; t += step) tick(t, "┬", t "h")
      axis = ""; for (x = 0; x <= width; x++) axis = axis cell[x]
      printf "%" lw "s └%s\n", "", axis
      printf "%" lw "s  %s\n", "", labels
    }'
}

if [ "$CHART" -eq 1 ]; then
  draw_chart
fi

i=0 min_h="" max_h="" min_tag="" max_tag="" first_ts="" last_ts=""
tab=$(printf '\t')

if [ "$CHART" -eq 0 ]; then
  printf '%-10s  %-20s  %14s\n' "Version" "Released (UTC)" "Lifespan (hrs)"
  printf '%-10s  %-20s  %14s\n' "-------" "--------------" "--------------"
fi

# Fed by a here-document, not a pipe, so the variables set here outlive the loop.
while IFS="$tab" read -r ts tag iso _ latest hours; do
  time=${iso#*T}
  date_str="${iso%T*} ${time%:*}"
  i=$((i + 1))
  first_ts=${first_ts:-$ts}
  last_ts=$ts

  note=""
  [ "$latest" -eq 0 ] || note="still current"
  [ "$i" -ne "$mini" ] || min_h=$hours min_tag=$tag
  [ "$i" -ne "$maxi" ] || max_h=$hours max_tag="$tag${note:+, $note}"
  [ "$CHART" -eq 1 ] || printf '%-10s  %-20s  %14s%s\n' "$tag" "$date_str" "$hours" "${note:+  (latest, $note)}"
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
