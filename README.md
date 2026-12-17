# release-lifespans.sh

Lists every release of a GitHub repository with its release date and its
**lifespan**: how many hours it was the latest release before the next one came
out. It then prints a summary with the release count and the shortest, longest
and average lifespans.

It defaults to [TrunkRecorder/trunk-recorder-pro](https://github.com/TrunkRecorder/trunk-recorder-pro),
but works with any public repository that publishes GitHub releases.

## Requirements

- A POSIX `sh` and `awk`
- [`jq`](https://jqlang.org/)
- Either the [GitHub CLI](https://cli.github.com/) (`gh`), logged in, or `curl`

If `gh` is installed and logged in, the script uses it. Otherwise it uses `curl`
without logging in, which GitHub limits to 60 requests an hour. That's enough
for occasional use: each run needs one request per 100 releases.

## Usage

```
./release-lifespans.sh [--csv | --chart [--log | --linear]] [owner/repo]
```

| Option        | What it does                                                         |
|---------------|----------------------------------------------------------------------|
| *(none)*      | Prints a table of releases, then the summary.                        |
| `--csv`       | Prints the releases as CSV, with no summary.                         |
| `--chart`     | Prints a bar chart of lifespans in place of the table, then the summary. |
| `--log`       | With `--chart`, always uses a log scale.                             |
| `--linear`    | With `--chart`, always uses a linear scale.                          |
| `-h`, `--help`| Shows usage.                                                         |
| `owner/repo`  | The repository to report on. Defaults to `TrunkRecorder/trunk-recorder-pro`. |

`--csv` and `--chart` can't be used together, nor can `--log` and `--linear`,
which both need `--chart`. An unknown option or a bad
combination exits with code 2; a repository with no releases exits with code 1.

## Output

### Table (default)

```
Version     Released (UTC)        Lifespan (hrs)
-------     --------------        --------------
v0.1.0      2026-10-02 02:27                24.1
v0.1.1      2026-10-03 02:33                15.9
...
v0.6.5      2026-12-05 16:19                50.5  (latest, still current)

Summary for TrunkRecorder/trunk-recorder-pro
  Report produced:    2026-12-07 14:05:12 UTC
  Total releases:     50
  Shortest lifespan:  v0.1.6 (0.2 hours)
  Longest lifespan:   v0.3.8 (140.5 hours)
  Average lifespan:   31.6 hours (completed releases)
  (Longest includes the latest release's lifespan so far; shortest and average do not.)
```

### CSV (`--csv`)

```
version,released_utc,lifespan_hours,is_latest
"v0.1.0",2026-10-02T02:27:56Z,24.1,false
...
"v0.6.5",2026-12-05T16:19:10Z,50.7,true
```

Dates are full ISO 8601 timestamps in UTC. CSV output has no "report
produced" line, so the file stays plain CSV. Save it with
`./release-lifespans.sh --csv > lifespans.csv`.

### Chart (`--chart`)

```
 v0.3.8 │██████████████████████████████████████████████████████████▌ 140.5 h (longest)
 v0.3.9 │████████████▋
 ...
 v0.6.5 │░░░░░░░░░░░░░░░░░░░░░ 50.7 h (latest, still current)
        └┬─────────┬─────────┬─────────┬─────────┬─────────┬─────────┬
         0h        24h       48h       72h       96h       120h      144h
```

- One bar per release, oldest at the top.
- The latest release is shaded (`░`) because its lifespan is still growing.
- Only the shortest, longest and latest bars are labelled with their value; use
  the table for the rest.
- The chart fits the terminal width. Set `COLUMNS` to change it, e.g.
  `COLUMNS=120 ./release-lifespans.sh --chart`.
- On a linear scale, the axis is ticked in whole days (24 h, 48 h, ...), spaced
  further apart on narrow terminals.
- It needs a terminal and font that show Unicode block characters.

#### Log scale

The chart switches to a log scale when the longest lifespan is at least 10 hours
and more than 20 times the median completed lifespan. On a linear scale, a
lifespan that long would squash most of the other bars. Use `--log` or
`--linear` to choose the scale yourself.

```
Release lifespans in hours, log scale (█ completed, ░ latest, still current)

jq-1.5rc1 │███████████████████████████████████████████████▊
jq-1.5rc2 │███████████████████████████████████▎
 ...
   jq-1.6 │█████████████████████████████████████████████████████████▏ 41589.2 h (longest)
 ...
 jq-1.8.1 │██████████████████████████████████████████████████▏
 jq-1.8.2 │░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░ 4309.4 h (latest, still current)
          └┼──┬─┬┬┬┬┬┼──┬─┬┬┬┬┬┼──┬─┬┬┬┬┬┬┼──┬┬─┬┬┬┬┼──┬─┬┬┬┬┬┼──┬─┬┬┬
           0.1h      1h        10h        100h      1000h     10000h
```

- The heading says "log scale", and the ticks are unevenly spaced: `┼` marks each
  power of ten and `┬` the multiples in between (2 to 9 times, or just 2 and 5
  times, or none, depending on the room).
- Bar lengths aren't proportional: a bar twice as long is much more than twice
  the lifespan.
- The axis starts at 1 hour, or at 0.1 hours if any completed lifespan is under an
  hour. Anything shorter than that is drawn as a sliver.

## How lifespans are worked out

- Releases are sorted by their **publish date** (`published_at`), not by
  version number. Draft releases are skipped; pre-releases are included.
- A release's lifespan is the time from its publish date to the next release's
  publish date, in hours to one decimal place.
- The **latest release** has no next release yet, so its lifespan is measured
  up to now and is marked "still current". It counts toward the **longest**
  lifespan, so the summary shows when it has outlasted every earlier release.
  It is left out of the **shortest** and the **average**, since it's still
  growing.
- The average is the time from the first release to the latest, divided by the
  number of completed lifespans.
- All times are UTC. The summary shows when the report was produced; this is
  also the "now" used for the latest release's lifespan so far.
