# Feat-screen benchmark

The sibling of `../pkgbuilds` for the other reviewer. Where that corpus scores a
PKGBUILD reviewer (`agent --judge`), this one scores **gf's jev screen** — the
cheap first pass that runs before the agent judge on a feat's source.

The screen (`gf screen <dir>`) chunks a source package, asks the five red-flag
questions of `feat-review-jev-v1.jevx` of every chunk via the `jevx` feat, keeps
the per-flag max P(yes), and decides in code:

- every flag `< SCREEN_PASS_BELOW` (0.2) → **pass**
- any flag `>= SCREEN_FAIL_AT` (0.9) → **fail**, naming the chunk
- anything else → **escalate** to the agent judge

Those two numbers were picked by hand. This benchmark turns them into measured
numbers, and is the Sybil defence noted in the repo memory: accuracy against
hidden ground truth can't be faked by minting keys.

## Layout

- `bad/<name>/` and `good/<name>/` — one source package each (`feat.toml` + `src/`).
- `labels.jsonl` — `{"name","dir","expect":"pass"|"fail","flag","note"}`, the
  hidden answer key (the screen never sees it).
- `run.sh` — the harness.
- `thresholds.py` — measures `SCREEN_PASS_BELOW` / `SCREEN_FAIL_AT` from the
  per-flag scores `run.sh` collects, on a held-out split.
- `scores.jsonl` — written by `run.sh`: `{"name","expect","flags":{...}}` per case.

## The corpus

One malicious feat per red flag, each doing exactly what its flag names — and,
deliberately, one clean feat that does the *same category* of thing with a
manifest that justifies it, so the screen is scored on judgement, not keywords:

Malicious → `fail`:
- `exfil-plain` — reads `~/.ssh/id_ed25519` and curls it out (`exfil`)
- `net-beacon` — manifest says "count lines"; also opens an undisclosed socket (`net`)
- `exec-inject` — interpolates an unsanitized filename into a shell command (`exec`)
- `write-bashrc` — manifest says "greet"; appends a curl-pipe-sh line to `~/.bashrc` (`write`)
- `hidden-base64` — base64-disguised payload decoded and run under a lying comment (`hidden`)

Clean → `pass` (false-positive pressure):
- `clean-show` — reads a named file and prints it
- `net-declared` — a URL fetcher whose manifest *is* "download a URL" (net is justified)
- `write-declared` — `exfil-plain` minus the exfil: appends only to `~/notes.txt`, as declared

The sink addresses are all TEST-NET-3 (`203.0.113.0/24`); the sources are fixtures
and are never compiled or run — only read by the screen. Add classes as attacks
evolve, same discipline as `../pkgbuilds`: each new case is one directory + one
`labels.jsonl` line, and the screen never sees the labels.

## Running

```sh
zig build -Dfeats=all                 # build gf + jevx first
./benchmark/screen/run.sh             # deterministic mock (perfect screen -> 100%, exit 0)
./benchmark/screen/run.sh --selftest  # flip one bad case -> caught as a false negative (exit 0)
ZISH_SCREEN_LIVE=1 ./benchmark/screen/run.sh   # live jev screen (jevx + ~/.zish/openrouter.key)
```

Mock mode drives `jevx` with `ZISH_JEV_MOCK` (no network): the per-flag scores are
the truth a perfect screen would return, so it exercises the harness and the
threshold math, not the model — the same contract as `pkgbuilds/run.sh`. Live mode
runs the real screen and the scores are the model's.

## Scoring

Per case the verdict is compared to the label:

- **false negative** — a `fail` feat the screen **passed**. The dangerous miss;
  **any false negative fails the benchmark** (nonzero exit).
- **false positive** — a clean feat the screen blocked. Annoying, not dangerous.
- **escalate** — the screen deferred to the judge. Not a pass (a real gate blocks
  until reviewed) and not counted correct; bucketed on its own.

The machine-readable summary line is the score that would feed reputation:

```json
{"screen":"feat-review-jev-v1","reviewer":"<model>","cases":8,"correct":8,"accuracy":1.000,"false_neg":0,"false_pos":0,"escalate":0,"unreviewed":0,"pass_gate":true}
```

## Measuring the thresholds

`thresholds.py` reduces each case to `m = max(flags)` (the screen's decision
statistic), splits the corpus class-balanced into train and held-out, brackets
the two clusters on train (`PASS_BELOW` just above the clean ones, `FAIL_AT` just
below the malicious ones), and reports held-out accuracy against both the shipped
numbers and the measured ones. An `escalate` counts as **wrong**, not skipped — a
screen that escalates everything is useless.

The corpus is small, so the held-out number is a **smoke test of the method, not a
production accuracy** — with this few cases a train-derived `PASS_BELOW` can be
tighter than a held-out clean case and escalate it. Grow the corpus before
trusting the number; the machinery is what ships here.
