#!/bin/sh
# List each release of a repo with its release date and how many hours it was
# live (its lifespan) before the next release, then summarise.
#
# Usage: ./release-lifespans.sh [--csv | --chart [--log | --linear]]
#                               [--tags [--match GLOB]] [owner/repo | URL | path]
#   --csv   Print the per-release rows as CSV (no summary), for spreadsheets etc.
#           Columns: version,released_utc,lifespan_hours,is_latest
#   --chart Show a bar chart of lifespans instead of the table, then the summary.
#           The scale is linear, or logarithmic when the longest lifespan is
#           over 20 times the median; --log or --linear forces one.
#   --tags  Use git tags instead of published releases. Works with any git repo,
#           including a local path. Remote tags are fetched to a temporary
#           directory, which is deleted on exit.
#   --match With --tags, count only the tags matching GLOB (quote it). By default,
#           only tags that look like versions count.
# owner/repo is a GitHub repo. Give a URL for GitLab, Gitea or Forgejo, or, with
# --tags, for any other git host.
# Needs: jq, and either gh (authenticated) or curl. GitLab, Gitea and Forgejo
# need curl. --tags needs git, not gh or curl.
set -eu

# Print the comment at the top of this file.
usage() { sed -n '1d; /^#/!q; s/^# \{0,1\}//p' "$0"; }

nl='
'
tab=$(printf '\t')

# Messages can include text from the user or a server, so they're printed with
# printf (some echos expand backslashes) and without control characters.
clean() { printf '%s' "$1" | tr -d '\000-\037\177'; }
say() { printf '%s\n' "$(clean "$1")" >&2; }
die() { say "$1"; exit 1; }
bad_usage() { say "$1"; exit 2; }
need() { command -v "$1" >/dev/null 2>&1 || die "$2 needs $1, which isn't installed"; }

CSV=0
CHART=0
SCALE=""   # empty: chosen from the data
TAGS=0
MATCH=""   # empty: tags that look like versions
REPO=TrunkRecorder/trunk-recorder-pro
have_repo=0
while [ $# -gt 0 ]; do
  case $1 in
    --csv) CSV=1 ;;
    --chart) CHART=1 ;;
    --log|--linear)
      [ -n "$SCALE" ] && [ "$SCALE" != "${1#--}" ] && bad_usage "--log and --linear can't be used together"
      SCALE=${1#--} ;;
    --tags) TAGS=1 ;;
    --match)
      [ $# -gt 1 ] && [ -n "$2" ] || bad_usage "--match needs a pattern, e.g. --match 'v*'"
      MATCH=$2
      shift ;;
    -h|--help) usage; exit 0 ;;
    -*) say "Unknown option: $1"; usage >&2; exit 2 ;;
    *)
      [ "$have_repo" -eq 0 ] || bad_usage "Only one repo may be given"
      REPO=$1 have_repo=1 ;;
  esac
  shift
done
[ "$CSV" -eq 1 ] && [ "$CHART" -eq 1 ] && bad_usage "--csv and --chart can't be used together"
[ "$CHART" -eq 0 ] && [ -n "$SCALE" ] && bad_usage "--log and --linear need --chart"
[ "$TAGS" -eq 0 ] && [ -n "$MATCH" ] && bad_usage "--match needs --tags"

# Whether $1 is safe to use as a remote repo, given the host (with any user and
# port) and path it was split into: a strict allowlist, so that nothing in it can
# be special to the shell, curl, git, ssh or the terminal. Runs in a subshell, so
# that the locale (which affects ranges like A-Z) is only set here.
valid_remote() (
  LC_ALL=C
  export LC_ALL
  [ "${#1}" -le 512 ] || exit 1
  case $1 in ""|-*|*::*|*[!A-Za-z0-9._~/:@+-]*) exit 1 ;; esac
  case $2 in -*|@*|*:*@*|*@*@*|*/*) exit 1 ;; esac    # no passwords
  case ${2#*@} in ""|[!A-Za-z0-9]*) exit 1 ;; esac    # no options for ssh
  case /$3/ in *//*|*/./*|*/../*) exit 1 ;; esac
)

# Work out where the repo is. Sets LOCAL to its directory, or GITHUB to its
# owner/repo, or API to its host's base URL and RPATH to its path there. For any
# remote repo, sets GIT_URL to what git should fetch from.
LOCAL="" GITHUB="" API="" RPATH="" GIT_URL=""
case $REPO in
  .|..|./*|../*|/*) LOCAL=$REPO ;;
  file:///*) LOCAL=${REPO#file://} ;;
esac
if [ -n "$LOCAL" ]; then
  [ "$TAGS" -eq 1 ] || bad_usage "A local repo has no published releases; add --tags to use its git tags"
  [ -d "$LOCAL" ] || die "No such directory: $LOCAL"
else
  REPO=${REPO%/}
  scheme=https host=""   # an unknown form leaves host empty, which is invalid
  case $REPO in
    https://*/*|http://*/*|ssh://*/*|git://*/*)
      scheme=${REPO%%://*} rest=${REPO#*://}
      host=${rest%%/*} RPATH=${rest#*/} ;;
    *://*) ;;
    *@*:*) host=${REPO%%:*} RPATH=${REPO#*:}; RPATH=${RPATH#/} ;;
    */*/*|*[:@~+]*) ;;
    */*) host=github.com RPATH=$REPO ;;
  esac
  valid_remote "$REPO" "$host" "$RPATH" ||
    bad_usage "Invalid repo: expected owner/repo, a git URL, or (with --tags) a local path"
  GIT_URL=$REPO
  host=${host#*@} RPATH=${RPATH%.git}
  case $scheme in ssh|git) scheme=https host=${host%%:*} ;; esac   # the port isn't the web server's
  host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')
  case $host in
    github.com|www.github.com)
      case $RPATH in
        */*/*|/*|*/) ;;
        */*) GITHUB=$RPATH REPO=$RPATH GIT_URL=https://github.com/$RPATH ;;
      esac
      [ -n "$GITHUB" ] || bad_usage "Invalid repo: a GitHub URL should end in owner/repo" ;;
    *) API=$scheme://$host ;;
  esac
fi

# Turn releases into rows of "epoch<TAB>tag<TAB>iso-date". The first filter reads
# any forge's releases: GitLab calls the date released_at, and the others
# published_at. Drafts and GitLab's upcoming releases are left out. Dates may have
# fractions of a second and a UTC offset. Control characters in tags are dropped.
JQ_ROWS='
  def row($epoch; $tag):
    ($tag | explode | map(select(. >= 32 and (. < 127 or . > 159))) | implode) as $t
    | select($t != "")
    | "\($epoch)\t\($t)\t\($epoch | todateiso8601)";'
JQ_RELEASES=$JQ_ROWS'
  def epoch:
    capture("^(?<t>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8})([.][0-9]+)?(Z|(?<s>[+-])(?<h>[0-9]{2}):?(?<m>[0-9]{2}))$")
    | (.t + "Z" | fromdateiso8601)
      - (if .s then (if .s == "-" then -1 else 1 end) * ((.h | tonumber) * 3600 + (.m | tonumber) * 60) else 0 end);
  def releases:
    .[] | objects | select((.draft or .upcoming_release) | not)
    | (.tag_name | strings) as $tag
    | (.released_at // .published_at | epoch?) as $epoch
    | row($epoch; $tag);'
# For a slurped page: how many releases it has, or -1 if it isn't a list, then rows.
JQ_PAGE=$JQ_RELEASES'
  if length == 1 and (.[0] | type) == "array" then .[0] | length, releases else -1 end'
JQ_TAGS=$JQ_ROWS'
  split("\t") | (.[0] | tonumber?) as $epoch | row($epoch; .[1])'

# Fetch URL $1, setting BODY and CODE (the HTTP status).
http_get() {
  case $1 in https:*) protos="=https" ;; *) protos="=http,https" ;; esac
  # -g stops curl expanding [1-9] and {a,b} in the URL into many requests.
  BODY=$(curl -gsSL --proto "$protos" --proto-redir "$protos" --max-time 120 \
    --max-filesize 100000000 -w '\n%{http_code}' "$1") ||
    die "Couldn't fetch $1"
  CODE=${BODY##*"$nl"}
  BODY=${BODY%"$nl"*}
}

# Read every page of a releases API into rows. $1 is the URL, up to the page
# number. Returns 1 if there's no such API or repo there. Any other failure is
# fatal, so that a passing error can't change which source gets used.
api_releases() {
  rows="" page=1
  while :; do
    http_get "$1$page"
    count=-1
    case $CODE in
      200)
        page_rows=$(printf '%s\n' "$BODY" | jq -rs "$JQ_PAGE" 2>/dev/null) || page_rows=-1
        count=${page_rows%%"$nl"*} ;;
      429|5*) die "The server returned HTTP $CODE for $1$page; try again later" ;;
    esac
    if [ "$count" -lt 0 ]; then
      [ "$page" -gt 1 ] || return 1
      die "Unexpected reply (HTTP $CODE) for $1$page"
    fi
    [ "$count" -gt 0 ] || return 0
    rows=$rows${page_rows#"$count"}$nl
    page=$((page + 1))
    [ "$page" -le 100 ] || die "Gave up after 100 pages of releases from $1"
  done
}

fetch_releases() {
  if [ -n "$GITHUB" ]; then
    SOURCE="GitHub releases"
    if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
      rows=$(gh api --paginate "repos/$GITHUB/releases?per_page=100") ||
        die "Couldn't get the releases of $GITHUB from GitHub"
      rows=$(printf '%s\n' "$rows" | jq -r "$JQ_RELEASES releases")
    else
      need curl "Reading GitHub releases without a logged-in gh"
      api_releases "https://api.github.com/repos/$GITHUB/releases?per_page=100&page=" ||
        die "Couldn't get the releases of $GITHUB from GitHub (HTTP $CODE): no such public repo, or over the hourly limit"
    fi
    return
  fi
  need curl "Reading releases from $API"
  SOURCE="GitLab releases"
  id=$(printf '%s\n' "$RPATH" | sed 's,/,%2F,g')
  api_releases "$API/api/v4/projects/$id/releases?per_page=100&page=" && return
  case $RPATH in
    */*/*) ;;   # Gitea has no nested groups
    */*)
      SOURCE="Gitea/Forgejo releases"
      api_releases "$API/api/v1/repos/$RPATH/releases?limit=50&page=" && return ;;
  esac
  die "No releases API found for $REPO: there's no such public repo, or its host isn't GitLab, Gitea or Forgejo. --tags works with any git host."
}

# Pass on the lines whose last tab-separated field, a tag, is one to count.
pick_tags() {
  while IFS= read -r line; do
    name=${line##*"$tab"}
    if [ -n "$MATCH" ]; then
      # shellcheck disable=SC2254 # it's meant to be a pattern
      case $name in $MATCH) printf '%s\n' "$line" ;; esac
    else
      case $name in *[0-9][._][0-9]*|v[0-9]*) printf '%s\n' "$line" ;; esac
    fi
  done
}

tags() { if [ "$1" -eq 1 ]; then echo "1 tag"; else echo "$1 tags"; fi; }

count_lines() { printf '%s\n' "$1" | awk 'NF { n++ } END { print n + 0 }'; }

# Reduce the tags in $list to the ones to count, saying how many were skipped.
choose_tags() {
  total=$(count_lines "$list")
  [ "$total" -gt 0 ] || die "No tags found for $REPO"
  list=$(printf '%s\n' "$list" | pick_tags)
  skipped=$((total - $(count_lines "$list")))
  if [ -n "$MATCH" ]; then
    [ "$skipped" -lt "$total" ] || die "No tags match $MATCH (out of $total)"
  else
    [ "$skipped" -lt "$total" ] || die "No tags are named like a version (out of $total); use --match '*' to include all tags"
    [ "$skipped" -eq 0 ] || say "Skipped $(tags "$skipped") not named like a version; use --match '*' to include all tags"
  fi
}

# List the tags of the repo in directory $1 as "epoch<TAB>tag". The date is when
# an annotated tag was made, or else its commit's. Very old annotated tags have no
# date of their own, so they use their commit's. Tags on other objects have none.
dated_tags() {
  git -C "$1" for-each-ref refs/tags \
    --format='%(creatordate:unix)%09%(*committerdate:unix)%09%(refname:strip=2)' |
    awk -F'\t' -v OFS='\t' '{ print ($1 != "" ? $1 : $2), $3 }'
}

fetch_tags() {
  need git "--tags"
  SOURCE="git tags"
  # Never prompt, never use transports that run commands, and ignore any repo
  # that the environment points to.
  export GIT_TERMINAL_PROMPT=0 GIT_ALLOW_PROTOCOL=https:http:ssh:git:file
  unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_NAMESPACE GIT_OBJECT_DIRECTORY GIT_INDEX_FILE

  if [ -n "$LOCAL" ]; then
    git -C "$LOCAL" rev-parse --git-dir >/dev/null || die "Couldn't read a git repo in $LOCAL"
    list=$(dated_tags "$LOCAL")
    choose_tags
  else
    need mktemp "--tags with a remote repo"
    # git fetch --stdin needs git 2.29.
    version=$(git --version)
    printf '%s\n' "$version" | awk '{ split($3, v, "."); exit (v[1] * 1000 + v[2] < 2029) }' ||
      die "--tags with a remote repo needs git 2.29 or later; this is $version"
    list=$(git ls-remote --tags --refs -- "$GIT_URL") || die "Couldn't list the tags of $REPO"
    # Keep only names that git allows, as they're about to be used in refspecs.
    list=$(printf '%s\n' "$list" | awk -F'\t' -v OFS='\t' '
      sub(/^refs\/tags\//, "", $2) && $2 !~ /[[:cntrl:] ~^:?*\\[]/ { print $1, $2 }')
    choose_tags

    format=sha1
    oid=${list%%"$tab"*}
    [ "${#oid}" -ne 64 ] || format=sha256
    tmp=""
    trap '[ -z "$tmp" ] || rm -rf "$tmp"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/release-lifespans.XXXXXX") || die "Couldn't make a temporary directory"
    say "Fetching $(tags "$(count_lines "$list")") from $REPO..."
    git init -q --bare --template= --object-format="$format" "$tmp"
    # Only the tagged commits, and not their files if the host can leave them out.
    # git's messages are only shown if it fails, as it warns if the host can't.
    # Asking by object ID avoids git searching every ref for each name, which takes
    # several seconds for 5000 tags.
    log=$(printf '%s\n' "$list" | awk -F'\t' '{ print "+" $1 ":refs/tags/" $2 }' |
      git -C "$tmp" -c gc.auto=0 -c maintenance.auto=false fetch -q --depth=1 --filter=tree:0 \
        --no-tags --no-recurse-submodules --stdin -- "$GIT_URL" 2>&1) ||
      { printf '%s\n' "$log" | tr -d '\000-\010\013-\037\177' >&2; die "Couldn't fetch the tags of $REPO"; }
    list=$(dated_tags "$tmp")
    rm -rf "$tmp"
    tmp=""
  fi

  rows=$(printf '%s\n' "$list" | jq -rR "$JQ_TAGS")
  undated=$(($(count_lines "$list") - $(count_lines "$rows")))
  [ "$undated" -eq 0 ] || say "Skipped $(tags "$undated") with no date"
}

need jq "This script"
if [ "$TAGS" -eq 1 ]; then fetch_tags; else fetch_releases; fi

# Published releases as "epoch<TAB>tag<TAB>iso-date", oldest first.
rows=$(printf '%s\n' "$rows" | awk 'NF' | sort -n)

if [ -z "$rows" ]; then
  if [ "$TAGS" -eq 1 ]; then die "No dated tags found for $REPO"; fi
  die "No releases found for $REPO; --tags uses its git tags instead"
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
n=$(count_lines "$rows")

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
printf '%s\n' "Summary for $(clean "$REPO")"
echo "  Source:             $SOURCE"
echo "  Report produced:    $(jq -nr --argjson t "$now" '$t | strftime("%Y-%m-%d %H:%M:%S UTC")')"
echo "  Total releases:     $n"
if [ "$n" -gt 1 ]; then
  avg=$(awk -v a="$first_ts" -v b="$last_ts" -v k="$((n - 1))" 'BEGIN { printf "%.1f", (b - a) / 3600 / k }')
  [ -n "$min_tag" ] && printf '%s\n' "  Shortest lifespan:  $min_tag ($min_h hours)"
  printf '%s\n' "  Longest lifespan:   $max_tag ($max_h hours)"
  echo "  Average lifespan:   $avg hours (completed releases)"
  echo "  (Longest includes the latest release's lifespan so far; shortest and average do not.)"
fi
