# kaggle-hub reference implementation

`kaggle-hub` is a small executable that sits between the Kaggle CLI and its callers. The KaggleMenuBar app and your own scripts or agents can all call it, so they share one cache and one request budget instead of each polling Kaggle on its own. This directory is the public reference for its contract. It uses only the Python 3.11+ standard library.

## Contract

`kaggle-hub monitor-snapshot` prints one JSON object on stdout and exits 0:

```json
{"activeRuns":[{"ref":"owner/slug","title":"str","status":"QUEUED","lastRunAt":"2026-10-19T12:00:00.000000","project":null,"accelerator":"GPU",
   "queueEstimate":{"p50":900,"p75":1800,"runs":12}}],
 "notebooksChecked":1,"unavailableCount":0,"checkedAt":1792411200.0,
 "queue":{"days":90,"blockHours":3,"accelerators":{"GPU":{
   "runs":156,"delayedRuns":30,"p50":3,"p75":5,"p90":1151,
   "byHour":[{"hour":0,"runs":13,"p75":4,"days":3,"busyDays":0,"busyWait":null,"avgWait":4}],
   "byWeekday":[{"weekday":0,"runs":20,"p75":683,"days":5,"busyDays":2,"busyWait":683,"avgWait":1607}],
   "byWeek":[{"weekday":2,"hour":9,"runs":3,"p75":11375,"days":3,"busyDays":3,"busyWait":9332,"avgWait":7480}],
   "demand":{"level":"low","longestWait":4,"recentRuns":2,"waiting":false,"cancelled":false,"age":1860}}}}}
```

- `status` is `QUEUED` or `RUNNING`.
- `lastRunAt` is UTC with no zone suffix, in the format `%Y-%m-%dT%H:%M:%S.%f`, or `null`.
- `project` is a string or `null`.
- `accelerator` is `CPU`, `GPU`, `TPU` or `null` when the hub does not know. Older hubs leave it out, which the app reads as `null`. The app also accepts a Kaggle machine shape such as `NvidiaTeslaT4`.
- `queueEstimate` is how much longer a queued run may wait, in seconds: the median and 75th percentile left among past runs on the same hardware that waited longer than it has. `null` for running runs, in the first 2 minutes, or with fewer than 5 such runs. Older hubs leave it out.
- `notebooksChecked` counts the usable notebooks in the Kaggle list, plus tracked notebooks that the list does not show yet.
- `unavailableCount` counts notebooks Kaggle refused to report on (403, 404 or "Cannot access kernel"), plus list rows that had no valid `owner/slug` ref.
- `checkedAt` is the Unix time in seconds when the snapshot finished.
- `queue` summarizes how long past runs waited for a session, in seconds, for each accelerator with history. Older hubs leave it out, and the app then hides its queue chart. `byHour` has one entry per `blockHours` of the day and `byWeekday` one per day from Monday (`0`), both in the computer's local time. `byWeek` crosses the two and lists only blocks with runs; the app hides its week view without it. A wait counts in every block it ran through; a later block gets the time still to go when it began, if that is 2 minutes or more. `runs` counts runs pushed or waiting in the block, `days` the dates with any. Each date counts once, by its longest wait: `p75` is over dates, `busyDays` has the dates that reached 10 minutes `busyWait` is their median and `avgWait` the mean over all dates. All three waits are `null` without a date to measure. Older hubs leave out `days`, `busyDays`, `busyWait` and `avgWait`. Only waits that ended with a session count, so every figure outside `demand` is how long one took to get. `delayedRuns` waited 2 minutes or more. `demand` is the latest evidence from the last 3 hours: the longest wait of a run still queued for 2 minutes or more (`waiting` is `true`), or else the last wait to end, `age` seconds ago, with `cancelled` `true` if it got no session. A run queued for under 10 minutes does not overrule a longer wait that ended in that time. `longestWait` is the wait it rests on, and `level` is `low` under 2 minutes, `some` under 10, `high` from 10, `null` without evidence. Older hubs leave out `waiting`, `cancelled` and `age`.
- Nothing else is printed to stdout.

`--fresh` asks the hub to bypass cached answers because a person asked, for example with the app's refresh button. This hub reads the list and active runs on every snapshot, so it changes nothing here. The app repeats the call without it for hubs that reject it.

`kaggle-hub queue-stats` prints the `queue` object on its own, without contacting Kaggle.

On failure the command exits 2 and prints exactly one line to stderr, `kaggle-hub: <message>`. Messages are at most 300 characters and have `Bearer` tokens, `KGAT_` keys and `api_key`, `token` or `secret` values removed.

`kaggle-hub track REF [--project NAME] [--accelerator NAME]` records that a notebook was just pushed. `REF` is `owner/slug` or `https://www.kaggle.com/code/owner/slug`. `--accelerator` is `CPU`, `GPU`, `TPU` or a Kaggle machine shape such as `NvidiaTeslaT4` or `TpuV6E8`, stored as one of the three; anything else is an error. The notebook's elapsed time starts now, and the next snapshot re-checks its status. On macOS the command then posts the Darwin notification `app.kernelwatch.KernelWatch.refresh` so the app refreshes. It prints `{"ref":"owner/slug","trackedAt":1792411200.0}`.

A snapshot reports `accelerator` only for notebooks tracked with `--accelerator`: Kaggle's notebook list does not include it, and the hub makes no extra requests to find it.

## How a snapshot works

The hub runs `kaggle kernels list --mine --sort-by dateRun --page-size 100 --format json` and then `kaggle kernels status REF` only for notebooks that may have changed. All other notebooks are assumed finished. A notebook gets a status call when any of these holds:

1. It was last seen as queued, running or unknown (or never checked), and its listed run time is within the last 13 hours.
2. Its listed run time changed since the previous snapshot.
3. It is one of the 5 most recent runs within 24 hours and its last check is more than 120 seconds old.
4. It was tracked within the last hour.

`CANCEL_REQUESTED` is reported as `RUNNING`. `NEW_SCRIPT` is reported as `QUEUED` when the run started within the last hour, and is otherwise treated as an inactive draft. An unrecognized status is an error.

`lastRunAt` is the track time if it is newer than the listed run time. Otherwise, if the notebook was first seen active more than 12 hours after its listed run time, it is that first-seen time. Otherwise it is the listed run time, or the first-seen time when there is no listed run time.

## Queue history

A wait runs from `track` to Kaggle's `lastRunTime`, which is when the session started. A run pushed without `track` counts from the first snapshot that saw it queued. A run first seen already running has no known push time and is not recorded. A run cancelled after queuing for 2 minutes or more never got a session: it counts only towards `demand`. Tracking a notebook again more than 15 minutes after a push nothing saw waiting starts a new wait. Only runs tracked with `--accelerator` reach the summary. Waits are kept for 90 days. They come from your own runs, so they say when Kaggle is busy for you, not for everyone.

## Shared state and request budget

- State lives in `$KAGGLE_HUB_STATE_DIR`, default `~/.local/state/kaggle-hub-template/` (mode 0700), as one JSON file written atomically. A `flock` on a lock file serializes processes for the whole snapshot.
- Kaggle CLI calls are spaced at least `$KAGGLE_HUB_MIN_INTERVAL` seconds apart across processes (default 2.0).
- Each CLI call times out after 60 seconds.
- When the CLI reports `429` with `Too Many Requests` or `rate limit`, the hub stores a 300 second cooldown. Until it ends, every snapshot fails with `kaggle-hub: Kaggle rate limit: retry in N seconds.` without calling the CLI.
- The Kaggle executable is `$KAGGLE_CLI_PATH` if set, otherwise `kaggle` from `PATH`.
- Set `KAGGLE_HUB_NO_NOTIFY=1` to skip the Darwin notification, which the tests do.

## Install

```sh
install -m 755 hub-template/kaggle-hub ~/.local/bin/kaggle-hub
```

The app looks for the executable at `$KAGGLE_HUB_PATH`, then `~/.local/bin/kaggle-hub`, then `/opt/homebrew/bin/kaggle-hub`. If none exists, the app polls the Kaggle CLI directly.

## Calling track from a script

Call `track` right after a successful push so the app shows the run at once:

```sh
kaggle kernels push -p ./my-notebook && kaggle-hub track owner/slug --project my-project --accelerator GPU
```

## Tests

```sh
python3 -I -m unittest discover -s hub-template/tests -v
```

The tests replace the Kaggle CLI with a fake script and use a temporary state directory, so they make no network calls.
