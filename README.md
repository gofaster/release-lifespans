# release-lifespans.sh

Lists every release of a repository with its release date and its **lifespan**:
how many hours it was the latest release before the next one came out. It then
prints a summary with the release count and the shortest, longest and average
lifespans.

It works with any public repository that publishes releases on GitHub, GitLab,
Gitea or Forgejo (such as Codeberg), including self-hosted GitLab, Gitea and
Forgejo. With `--tags`, it works with any git repository, using tags in place of
releases.

## Requirements

A POSIX `sh` and `awk`, [`jq`](https://jqlang.org/), and:

| To read                            | You also need                                                  |
|------------------------------------|----------------------------------------------------------------|
| GitHub releases                    | The [GitHub CLI](https://cli.github.com/) (`gh`), logged in, or `curl` |
| GitLab, Gitea or Forgejo releases  | `curl`                                                         |
| Git tags (`--tags`)                | `git`. If the repository is remote, git 2.29 or later and `mktemp` |

No login is needed. For GitHub, the script uses `gh` if it's installed and logged
in. Otherwise it uses `curl` without logging in, which GitHub limits to 60
requests an hour. That's enough for occasional use: each run needs one request
per 100 releases, plus one.

GitHub only lists a repository's newest 1,000 releases without a login, or 10,000
with one. If there are more, the script says that the older ones are left out;
`--tags` can read them all.

A self-hosted server can be at the root of its host, or one level down, as in
`https://example.com/gitlab/group/project`.

## Usage

```
./release-lifespans.sh [--csv | --chart [--log | --linear]]
                       [--tags [--match GLOB]] <owner/repo | URL | path>
```

| Option         | What it does                                                         |
|----------------|----------------------------------------------------------------------|
| *(none)*       | Prints a table of releases, then the summary.                        |
| `--csv`        | Prints the releases as CSV, with no summary.                         |
| `--chart`      | Prints a bar chart of lifespans in place of the table, then the summary. |
| `--log`        | With `--chart`, always uses a log scale.                             |
| `--linear`     | With `--chart`, always uses a linear scale.                          |
| `--tags`       | Uses git tags in place of published releases. See [Git tags](#git-tags). |
| `--match GLOB` | With `--tags`, counts only the tags that match the pattern.          |
| `-h`, `--help` | Shows usage.                                                         |
| `owner/repo`   | A GitHub repository.                                                 |
| `URL`          | A repository on any host: `https://host/path`, `ssh://git@host/path` or `git@host:path`. |
| `path`         | With `--tags`, a local repository: `.`, or a path starting with `/`, `./` or `../`. |

```sh
./release-lifespans.sh jqlang/jq
./release-lifespans.sh https://gitlab.com/gitlab-org/cli
./release-lifespans.sh --chart https://codeberg.org/forgejo/forgejo
./release-lifespans.sh --tags https://git.sr.ht/~sircmpwn/scdoc
./release-lifespans.sh --tags --match 'v2.*' .
```

`--csv` and `--chart` can't be used together, nor can `--log` and `--linear`,
which both need `--chart`. `--match` needs `--tags`. An unknown option, a bad
combination, or a missing or invalid repository exits with code 2. A repository that
can't be read, or that has no releases, exits with code 1.

### Git tags

Git itself has no releases, only tags. Use `--tags` for hosts without a supported
releases API (such as kernel.org, SourceHut or Bitbucket), for local repositories,
and for projects that tag versions but don't publish releases. The script never
switches to tags by itself.

- By default, only tags that look like versions count: those with two numbers
  joined by `.` or `_` (`1.2`, `jq-1.5rc1`, `GIMP_3_2_8`), or starting with `v` and
  a number (`v255`). The script says how many it skipped.
- `--match` replaces that rule with your own pattern. Quote it, so that the shell
  doesn't expand it. `--match '*'` counts every tag.
- The date is when an annotated tag was made, or the commit's date for a
  lightweight tag. Either can be earlier than when the version was published.
- Two tags on the same commit can have the same date, which gives the first a
  lifespan of 0 hours. They're put in version order, with pre-releases (such as
  `-rc1` or `-beta`) before their final version.
- Remote tags are fetched to a temporary directory (in `TMPDIR`, or else `/tmp`),
  which is deleted on exit. That's usually a few MB, but it can be far more. See
  [Large downloads](#large-downloads).
- For a remote repository, only your global git settings apply, not those of a
  repository that you run the script from.
- An access token given in a web URL (`https://TOKEN@host/path`) is passed to git,
  but not printed.

Without `--tags`, the script writes nothing to disk.

### Large downloads

> **Note:** Some repositories make the script download a lot of data and take
> minutes or longer, mostly with `--tags`.

Likely cases, with rough figures measured in December 2026:

| Example                                                         | Time  | Data  | Why                                    |
|-----------------------------------------------------------------|-------|-------|----------------------------------------|
| `--tags https://git.kernel.org/pub/scm/git/git.git`             | 2 min | 57 MB | The host sends the files of all 1,022 tagged versions |
| The same, with `--match v2.56.0`                                | 30 s  | 14 MB | It sends the files of one version      |
| `renovatebot/renovate`, with `gh` logged in                     | 1 min | 50 MB (estimated) | 10,000 releases, with their notes, in 100 requests |
| For comparison: `--tags https://github.com/git/git`             | 5 s   | 4 MB  | GitHub can leave the files out         |

- **`--tags` on hosts without partial clone**, such as kernel.org and SourceHut, is
  the most likely to be slow, as they send the files of every tagged version. It
  depends on the size of the project: the Linux kernel is far bigger than git, so
  expect all of its tags on kernel.org to take far longer than the example above.
- **`--tags` on a plain HTTP file server** downloads the project's full history. The
  script says so when this happens.
- **Projects with thousands of releases**, such as those with automatic or nightly
  releases, need one request for every 50 or 100 releases.

To download less:

- Use a mirror on GitHub, GitLab or Codeberg if there is one. All of the Linux
  kernel's tags take 2 seconds and 5 MB from `https://github.com/torvalds/linux`.
- Use a narrower `--match`, such as `--match 'v2.5?.0'`.
- If you already have a clone, run `--tags` on its path, which downloads nothing. Run
  `git fetch --tags` in it first if it might be out of date.
- If `/tmp` is small or held in memory, set `TMPDIR` to a directory with more room.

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
  Source:             GitHub releases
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
`./release-lifespans.sh --csv owner/repo > lifespans.csv`.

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
  `COLUMNS=120 ./release-lifespans.sh --chart owner/repo`.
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

- Releases are sorted by their **publish date** (`published_at`, or `released_at`
  on GitLab), not by version number. Draft releases and GitLab's upcoming releases
  are skipped; pre-releases are included. With `--tags`, the
  [tag's date](#git-tags) is used instead.
- Releases or tags with no readable date, or dated more than 5 minutes in the
  future, are left out. The script says how many.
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
