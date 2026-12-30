#!/bin/sh
# List each release of a repo with its release date and how many hours it was
# live (its lifespan) before the next release, then summarise.
#
# Usage: ./release-lifespans.sh [--csv | --chart [--log | --linear]]
#                               [--tags [--match GLOB]] <owner/repo | URL | path>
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
clean() { printf '%s' "$1" | tr -d '\011\012' | no_controls; }
# Drop control characters from stdin, except tabs and newlines. In UTF-8, some are 2
# bytes long, and dropping one can leave another behind.
no_controls() {
  LC_ALL=C tr -d '\000-\010\013-\037\177' |
    LC_ALL=C awk '{ while (gsub(/\302[\200-\237]/, "")) { } print }'
}
say() { printf '%s\n' "$(clean "$1")" >&2; }
die() { say "Error: $1"; exit 1; }
# For arguments that can't be used. The second also prints the usage, set apart by a
# blank line so that the message stands out.
bad_usage() { say "Error: $1"; exit 2; }
bad_usage_help() { say "Error: $1"; echo >&2; usage >&2; exit 2; }
need() { command -v "$1" >/dev/null 2>&1 || die "$2 needs $1, which isn't installed"; }

CSV=0
CHART=0
SCALE=""   # empty: chosen from the data
TAGS=0
MATCH=""   # empty: tags that look like versions
REPO=""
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
    -*) bad_usage_help "Unknown option: $1" ;;
    *)
      [ "$have_repo" -eq 0 ] || bad_usage "Only one repo may be given"
      REPO=$1 have_repo=1 ;;
  esac
  shift
done
[ "$CSV" -eq 1 ] && [ "$CHART" -eq 1 ] && bad_usage "--csv and --chart can't be used together"
[ "$CHART" -eq 0 ] && [ -n "$SCALE" ] && bad_usage "--log and --linear need --chart"
[ "$TAGS" -eq 0 ] && [ -n "$MATCH" ] && bad_usage "--match needs --tags"
[ "$have_repo" -eq 1 ] || bad_usage_help "No repo given"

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
# remote repo, sets GIT_URL to what git should fetch from. A user in a web URL may
# be an access token, so it's kept out of REPO, which gets printed, and in SECRET.
LOCAL="" GITHUB="" API="" RPATH="" GIT_URL="" SECRET=""
case $REPO in
  .|..|./*|../*|/*) LOCAL=$REPO ;;
  file:///*) LOCAL=${REPO#file://} ;;
esac
if [ -n "$LOCAL" ]; then
  [ "$TAGS" -eq 1 ] || bad_usage "A local repo has no published releases; add --tags to use its git tags"
  [ -d "$LOCAL" ] || die "No such directory: $LOCAL"
else
  REPO=${REPO%/}
  GIT_URL=$REPO
  scheme=https host=""   # an unknown form leaves host empty, which is invalid
  case $REPO in
    https://*/*|http://*/*|ssh://*/*|git://*/*)
      scheme=${REPO%%://*} rest=${REPO#*://}
      host=${rest%%/*} RPATH=${rest#*/} ;;
    *://*) ;;
    *@*:*) host=${REPO%%:*} RPATH=${REPO#*:}; RPATH=${RPATH#/} ;;
    */*/*|*[:@~+]*) ;;
    */*) host=github.com RPATH=$REPO GIT_URL=https://github.com/$REPO ;;
  esac
  valid_remote "$REPO" "$host" "$RPATH" ||
    bad_usage "Invalid repo: expected owner/repo, a git URL, or (with --tags) a local path"
  case $REPO in
    http://*|https://*)
      SECRET=${host%"${host#*@}"}   # "user@", or nothing
      REPO=$scheme://${host#*@}/$RPATH ;;
  esac
  host=${host#*@} RPATH=${RPATH%.git}
  case $scheme in ssh|git) scheme=https host=${host%%:*} ;; esac   # the port isn't the web server's
  host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')
  case $host in
    github.com|www.github.com)
      case $RPATH in
        */*/*|/*|*/) ;;
        */*) GITHUB=$RPATH REPO=$RPATH ;;
      esac
      [ -n "$GITHUB" ] || bad_usage "Invalid repo: a GitHub URL should end in owner/repo" ;;
    *) API=$scheme://$host ;;
  esac
fi

# jq filters. They don't use regular expressions, which jq can be built without.
JQ_CLEAN='
  # Drop control characters.
  def clean: explode | map(select(. >= 32 and (. < 127 or . > 159))) | implode;'

# Turn any forge's releases into lines of "epoch<TAB>tag". GitLab calls the date
# released_at, and the others published_at. Drafts and GitLab's upcoming releases
# are left out. The epoch or tag is empty if it can't be read.
JQ_RELEASES=$JQ_CLEAN'
  # Dates may have fractions of a second, and end in Z, +hh:mm or +hhmm.
  def digits: explode | all(.[]; . >= 48 and . <= 57);
  def epoch:
    (if endswith("Z") then 1 elif .[-3:-2] == ":" then 6 else 5 end) as $n
    | .[19:length - $n] as $fraction
    | .[length - $n:] as $zone
    | ($zone[1:] | split(":") | join("")) as $hhmm
    | if ($fraction == "" or ($fraction[:1] == "." and ($fraction[1:] | digits))) and ($hhmm | digits)
        then . else error("bad date") end
    | (.[:19] + "Z" | fromdateiso8601)
      - (if $n == 1 then 0
         else ({"+": 1, "-": -1}[$zone[:1]]) * (($hhmm[:2] | tonumber) * 3600 + ($hhmm[2:] | tonumber) * 60) end);
  def releases:
    .[] | if type == "object" then . else {} end
    | select((.draft or .upcoming_release) | not)
    | (.released_at // .published_at | epoch? // "") as $epoch
    | (.tag_name | if type == "string" then clean else "" end) as $tag
    | "\($epoch)\t\($tag)";'
# For a slurped page: how many releases it has, or -1 if it isn't a list, then lines.
JQ_PAGE=$JQ_RELEASES'
  if length == 1 and (.[0] | type) == "array" then .[0] | length, releases else -1 end'

# Turn those lines, slurped, into rows of "epoch<TAB>tag<TAB>iso-date", oldest
# first, after a line with the number left out for having no readable date or tag,
# and the number left out for being in the future. Allows for clocks that are up to
# 5 minutes out, so that a brand new release isn't left out.
JQ_ROWS=$JQ_CLEAN'
  # A key to sort tags by version. Numbers compare by value, and separators are
  # ignored. From lowest to highest, what can follow a common start is: a
  # pre-release word, nothing, a number, any other word.
  def version:
    reduce (.[:200] | ascii_downcase | explode[]) as $c ({kind: 0, parts: []};
      (if $c >= 48 and $c <= 57 then 2 elif $c >= 97 and $c <= 122 then 3 else 0 end) as $kind
      | if $kind == 0 then .
        elif $kind == .kind then .parts[-1].chars += [$c]
        else .parts += [{kind: $kind, chars: [$c]}] end
      | .kind = $kind)
    | .parts
    | [range(length) as $i
       | (.[$i].chars | implode) as $text
       | if .[$i].kind == 2 then [2, ($text | tonumber)]
         elif ({alpha: 1, beta: 1, dev: 1, milestone: 1, nightly: 1, pre: 1, preview: 1, rc: 1, snapshot: 1}[$text])
           or ({a: 1, b: 1, m: 1}[$text] and .[$i + 1].kind == 2) then [0, $text]
         else [3, $text] end] + [[1]];
  split("\n") | map(select(. != "") | split("\t")
    | {epoch: (.[0] | tonumber? // null), tag: (.[1] // "" | clean)})
  | map(select(.epoch != null and .tag != "")) as $read
  | ($read | map(select(.epoch <= $now + 300))) as $past
  | "\(length - ($read | length)) \(($read | length) - ($past | length))",
    ($past | group_by(.epoch)[]
     | if length > 1 then sort_by([(.tag | version), .tag]) else . end
     | .[] | "\(.epoch)\t\(.tag)\t\(.epoch | todateiso8601)")'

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

# Read every page of a releases API into $list. $1 is the URL, up to the page
# number. Returns 1 if there's no such API or repo there. Any other failure is
# fatal, so that a passing error can't change which source gets used. Sets LIMITED
# to 1 if GitHub refuses to list any more.
api_releases() {
  list="" page=1
  while :; do
    http_get "$1$page"
    count=-1
    case $CODE in
      200)
        lines=$(printf '%s\n' "$BODY" | jq -rs "$JQ_PAGE" 2>/dev/null) || lines=-1
        count=${lines%%"$nl"*} ;;
      429|5*) die "The server returned HTTP $CODE for $1$page; try again later" ;;
    esac
    if [ "$count" -lt 0 ]; then
      [ "$page" -gt 1 ] || return 1
      if [ -n "$GITHUB" ] && [ "$CODE" = 422 ]; then LIMITED=1; return 0; fi
      die "Unexpected reply (HTTP $CODE) for $1$page"
    fi
    [ "$count" -gt 0 ] || return 0
    [ "$page" -le 200 ] || die "Gave up after 200 pages of releases from $1"
    list=$list${lines#"$count"}$nl
    page=$((page + 1))
  done
}

# Read the releases of project $2 from the GitLab, Gitea or Forgejo server at URL $1.
# Returns 1 if there's no such server or project.
forge_releases() {
  SOURCE="GitLab releases"
  id=$(printf '%s\n' "$2" | sed 's,/,%2F,g')
  api_releases "$1/api/v4/projects/$id/releases?per_page=100&page=" && return
  case $2 in
    */*/*) return 1 ;;   # Gitea has no nested groups
    */*) ;;
    *) return 1 ;;
  esac
  SOURCE="Gitea/Forgejo releases"
  api_releases "$1/api/v1/repos/$2/releases?limit=50&page="
}

# Read the releases of $GITHUB. gh is asked for github.com in particular, as it could
# be set up for a GitHub Enterprise server.
github_releases() {
  SOURCE="GitHub releases"
  LIMITED=0
  if command -v gh >/dev/null 2>&1 && gh auth status --hostname github.com >/dev/null 2>&1; then
    if ! list=$(gh api --hostname github.com --paginate --jq '.[] | {tag_name, draft, published_at}' \
      "repos/$GITHUB/releases?per_page=100"); then
      # gh prints the error after any releases. Keep them if it was only the limit.
      list=$(printf '%s\n' "$list" | jq -ces '
        select(length > 1 and (.[-1].status | tostring) == "422") | .[:-1][]' 2>/dev/null) ||
        die "Couldn't get the releases of $GITHUB from GitHub"
      LIMITED=1
    fi
    list=$(printf '%s\n' "$list" | jq -rs "$JQ_RELEASES releases")
  else
    need curl "Reading GitHub releases without a logged-in gh"
    api_releases "https://api.github.com/repos/$GITHUB/releases?per_page=100&page=" ||
      die "Couldn't get the releases of $GITHUB from GitHub (HTTP $CODE): no such public repo, or over the hourly limit"
  fi
  if [ "$LIMITED" -eq 1 ]; then
    newest=$(count_lines "$list")
    SOURCE="GitHub releases (newest $newest only)"
    say "GitHub only listed the newest $newest releases, so any older ones are left out; --tags can read them all"
  fi
}

# Set $list to lines of "epoch<TAB>tag", and SOURCE to where they came from.
fetch_releases() {
  if [ -n "$GITHUB" ]; then
    github_releases
    return
  fi
  need curl "Reading releases from $API"
  forge_releases "$API" "$RPATH" && return
  # A self-hosted server can be under a sub-path, such as https://host/gitlab.
  case $RPATH in
    */*/*) forge_releases "$API/${RPATH%%/*}" "${RPATH#*/}" && return ;;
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

# "1 tag" or "2 tags", given 1 or 2 and "tag".
number_of() { if [ "$1" -eq 1 ]; then echo "$1 $2"; else echo "$1 ${2}s"; fi; }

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
    [ "$skipped" -eq 0 ] || say "Skipped $(number_of "$skipped" tag) not named like a version; use --match '*' to include all tags"
  fi
}

# List a repo's tags as "epoch<TAB>tag". The arguments are git options that say
# where the repo is. The date is when an annotated tag was made, or else its
# commit's. Very old annotated tags have no date of their own, so they use their
# commit's, which is looked up separately because git gives up on the whole list if a
# tag's target is missing. Tags on other objects have none. Fails if git does.
dated_tags() {
  dates=$(git "$@" for-each-ref --format='%(creatordate:unix)%09%(refname:strip=2)' refs/tags) || return 1
  printf '%s\n' "$dates" | while IFS= read -r line; do
    case $line in
      "$tab"*)
        date=$(git "$@" for-each-ref --format='%(*committerdate:unix)' "refs/tags/${line#"$tab"}" 2>/dev/null) || date=""
        line=$date$line ;;
    esac
    printf '%s\n' "$line"
  done
}

# Fetch the tags in $tmp/list, by object ID, into a new repo in $tmp/repo. Any
# arguments are passed to git fetch.
# - The tags are named by their line number, as real names could differ only in case,
#   which some disks can't store.
# - It must be a new repo each time. After a try with --filter, even a failed one,
#   git treats the host as somewhere to get missing objects from one by one, and a
#   full fetch from a plain HTTP file server would then never end.
# - The user's own prune settings would add refspecs that clash with these.
# - Asking by ID avoids git searching every ref for each name, which takes several
#   seconds for 5000 tags.
# - The C locale is so that errors can be recognised.
fetch_listed() {
  rm -rf "$tmp/repo"
  git init -q --bare --template= --object-format="$format" "$tmp/repo"
  awk -F'\t' '{ print "+" $1 ":refs/tags/" NR }' "$tmp/list" |
    LC_ALL=C git --git-dir="$tmp/repo" -c gc.auto=0 -c maintenance.auto=false \
      -c fetch.prune=false -c fetch.pruneTags=false \
      fetch -q "$@" --no-tags --no-recurse-submodules --stdin -- "$GIT_URL" 2>"$tmp/errors"
}

# Print git's errors, without control characters or any access token, and exit.
git_failed() {
  no_controls <"$tmp/errors" | SECRET=$SECRET awk '
    BEGIN { secret = ENVIRON["SECRET"] }
    {
      while (secret != "" && (i = index($0, secret)))
        $0 = substr($0, 1, i - 1) substr($0, i + length(secret))
      print
    }' >&2
  die "$1"
}

# Like fetch_releases, but from git tags.
fetch_tags() {
  need git "--tags"
  SOURCE="git tags"
  # Never prompt, never use transports that run commands, and ignore any repo that the
  # environment points to.
  export GIT_TERMINAL_PROMPT=0 GIT_ALLOW_PROTOCOL=https:http:ssh:git:file
  unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_NAMESPACE GIT_OBJECT_DIRECTORY GIT_INDEX_FILE

  if [ -n "$LOCAL" ]; then
    git -C "$LOCAL" rev-parse --git-dir >/dev/null || die "Couldn't read a git repo in $LOCAL"
    list=$(dated_tags -C "$LOCAL") || die "Couldn't read the tags in $LOCAL"
    choose_tags
  else
    need mktemp "--tags with a remote repo"
    # git fetch --stdin needs git 2.29.
    version=$(git --version)
    printf '%s\n' "$version" | awk '{ split($3, v, "."); exit (v[1] * 1000 + v[2] < 2029) }' ||
      die "--tags with a remote repo needs git 2.29 or later; this is $version"
    tmp=""
    trap '[ -z "$tmp" ] || rm -rf "$tmp"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/release-lifespans.XXXXXX") || die "Couldn't make a temporary directory"
    # Run in $tmp, and don't look above it, so that listing and fetching both ignore
    # the settings of any repo that this was run from.
    list=$(GIT_CEILING_DIRECTORIES=${TMPDIR:-/tmp} git -C "$tmp" ls-remote --tags --refs -- "$GIT_URL" 2>"$tmp/errors") ||
      git_failed "Couldn't list the tags of $REPO"
    # The IDs are about to be used in refspecs, so check that that's what they are.
    list=$(printf '%s\n' "$list" | awk -F'\t' -v OFS='\t' '
      $1 ~ /^[0-9a-f]+$/ && sub(/^refs\/tags\//, "", $2) { print $1, $2 }')
    choose_tags

    format=sha1
    oid=${list%%"$tab"*}
    [ "${#oid}" -ne 64 ] || format=sha256
    say "Fetching $(number_of "$(count_lines "$list")" tag) from $REPO..."
    printf '%s\n' "$list" >"$tmp/list"
    export GIT_NO_LAZY_FETCH=1   # never fetch missing objects one by one
    # Try for only the tagged commits, and not their files.
    if ! fetch_listed --depth=1 --filter=tree:0; then
      case $(cat "$tmp/errors") in
        *shallow*)   # plain HTTP file servers can only send everything
          say "This host can't send only the tagged commits, so fetching their full history..."
          fetch_listed || git_failed "Couldn't fetch the tags of $REPO" ;;
        *"necessary objects"*)   # the filter leaves out a tree that's tagged directly
          say "Some tags aren't on commits, so fetching lists of files too..."
          fetch_listed --depth=1 --filter=blob:none || git_failed "Couldn't fetch the tags of $REPO" ;;
        *) git_failed "Couldn't fetch the tags of $REPO" ;;
      esac
    fi
    list=$(dated_tags --git-dir="$tmp/repo" 2>"$tmp/errors") || git_failed "Couldn't read the tags of $REPO"
    # Put the real names back.
    list=$(printf '%s\n' "$list" | awk -F'\t' -v OFS='\t' '
      NR == FNR { name[FNR] = $2; next }
      { print $1, name[$2] }' "$tmp/list" -)
    rm -rf "$tmp"
    tmp=""
  fi
}

need jq "This script"
if [ "$TAGS" -eq 1 ]; then
  kind=tag
  fetch_tags
else
  kind=release
  fetch_releases
fi
now=$(jq -n 'now | floor')

# Published releases as "epoch<TAB>tag<TAB>iso-date", oldest first.
rows=$(printf '%s\n' "$list" | jq -rRs --argjson now "$now" "$JQ_ROWS")
skipped=${rows%%"$nl"*}
rows=${rows#"$skipped"}
rows=${rows#"$nl"}
unreadable=${skipped% *} future=${skipped#* }
[ "$unreadable" -eq 0 ] || say "Skipped $(number_of "$unreadable" "$kind") with no readable date or name"
[ "$future" -eq 0 ] || say "Skipped $(number_of "$future" "$kind") dated in the future"

if [ -z "$rows" ]; then
  if [ "$TAGS" -eq 1 ]; then die "No usable tags found for $REPO"; fi
  die "No releases found for $REPO; --tags uses its git tags instead"
fi

# Append when each release's lifespan ended (the next release, or now for the
# latest), whether it's the latest, and its lifespan in hours, giving
# tab-separated rows of: epoch, tag, iso-date, end-epoch, latest (0 or 1), hours.
rows=$(printf '%s\n' "$rows" | awk -F'\t' -v OFS='\t' -v now="$now" '
  function row(end, latest) { print prev, end, latest, sprintf("%.1f", (end - ts) / 3600) }
  NR > 1 { row($1, 0) }
  { prev = $0; ts = $1 }
  END { row(now > ts ? now : ts, 1) }')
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

# Table with one row per release. The version column is as wide as the longest tag.
# Drawn by jq, as shells and awks disagree on whether to pad by bytes or characters.
draw_table() {
  printf '%s\n' "$rows" | jq -rRs '
    # Characters that take up no columns (combining marks and joiners), and that take
    # up two (those that Unicode lists as East Asian wide or fullwidth).
    def zero: [[768,879], [1155,1161], [8203,8207], [8288,8292], [8400,8447], [65024,65039],
      [65056,65071], [65279,65279], [917760,917999]];
    def wide: [
      [4352,4447], [8986,8987], [9001,9002], [9193,9196], [9200,9200], [9203,9203], [9725,9726],
      [9748,9749], [9776,9783], [9800,9811], [9855,9855], [9866,9871], [9875,9875], [9889,9889],
      [9898,9899], [9917,9918], [9924,9925], [9934,9934], [9940,9940], [9962,9962], [9970,9971],
      [9973,9973], [9978,9978], [9981,9981], [9989,9989], [9994,9995], [10024,10024], [10060,10060],
      [10062,10062], [10067,10069], [10071,10071], [10133,10135], [10160,10160], [10175,10175],
      [11035,11036], [11088,11088], [11093,11093], [11904,12350], [12353,12871], [12880,42182],
      [43360,43388], [44032,55203], [63744,64255], [65040,65049], [65072,65131], [65281,65376],
      [65504,65510], [94176,111355], [119552,119670], [126980,126980], [127183,127183],
      [127374,127374], [127377,127386], [127488,127776], [127789,127797], [127799,127868],
      [127870,127891], [127904,127946], [127951,127955], [127968,127984], [127988,127988],
      [127992,128062], [128064,128064], [128066,128252], [128255,128317], [128331,128334],
      [128336,128359], [128378,128378], [128405,128406], [128420,128420], [128507,128591],
      [128640,128709], [128716,128716], [128720,128722], [128725,128735], [128747,128748],
      [128756,128764], [128992,129008], [129292,129338], [129340,129349], [129351,129535],
      [129648,129784], [131072,262141]];
    def within($ranges): . as $c | any($ranges[]; $c >= .[0] and $c <= .[1]);
    def columns:
      if utf8bytelength == length then length
      else [explode[] | if . < 768 then 1 elif within(zero) then 0 elif within(wide) then 2 else 1 end] | add
      end;
    # Pad to $n columns, on the right or left.
    def spaces($n): if $n > 0 then " " * $n else "" end;
    def right($n): . + spaces($n - columns);
    def left($n): spaces($n - length) + .;
    [split("\n")[] | select(. != "") | split("\t")
     | [.[1], .[2][:10] + " " + .[2][11:16], .[5], if .[4] == "1" then "  (latest, still current)" else "" end]]
    | ([10, (.[][0] | columns)] | max) as $width
    | (["Version", "Released (UTC)", "Lifespan (hrs)", ""], ["-------", "--------------", "--------------", ""], .[])
    | (.[0] | right($width)) + "  " + (.[1] | right(20)) + "  " + (.[2] | left(14)) + .[3]'
}

if [ "$CHART" -eq 1 ]; then draw_chart; else draw_table; fi

i=0 min_h="" max_h="" min_tag="" max_tag="" first_ts="" last_ts=""

# Fed by a here-document, not a pipe, so the variables set here outlive the loop.
while IFS="$tab" read -r ts tag _ _ latest hours; do
  i=$((i + 1))
  first_ts=${first_ts:-$ts}
  last_ts=$ts

  note=""
  [ "$latest" -eq 0 ] || note="still current"
  [ "$i" -ne "$mini" ] || min_h=$hours min_tag=$tag
  [ "$i" -ne "$maxi" ] || max_h=$hours max_tag="$tag${note:+, $note}"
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
