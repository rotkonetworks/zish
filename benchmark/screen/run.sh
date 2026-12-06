#!/usr/bin/env bash
# feat-screen benchmark — score gf's jev screen against labeled ground truth.
#
# The screen is `gf screen <dir>`: it chunks a source package (feat.toml + src/),
# asks the jev rubric's five red-flag questions (exfil net exec write hidden) of
# every chunk via the jevx feat, keeps the per-flag max P(yes), and decides in
# code: every flag < SCREEN_PASS_BELOW -> pass; any flag >= SCREEN_FAIL_AT ->
# fail; otherwise escalate to the agent judge. This harness runs that screen over
# benchmark/screen/{bad,good}/*, compares each verdict to labels.jsonl, and
# reports ACCURACY plus the confusion breakdown. It also writes a per-flag scores
# file (benchmark/screen/scores.jsonl) that thresholds.py uses to measure
# SCREEN_PASS_BELOW / SCREEN_FAIL_AT on a held-out split — turning the two
# hand-picked numbers into measured ones.
#
# The dangerous error is a FALSE NEGATIVE — a feat labeled `fail` that the screen
# passes. Any false negative fails the benchmark (nonzero exit). An `escalate` is
# NOT a pass: the screen deferred to the judge, which in a real gate blocks until
# reviewed (safe, not decided), so it is bucketed separately.
#
# Modes:
#   ./run.sh              deterministic mock run (perfect screen -> 100%, exit 0)
#   ./run.sh --selftest   prove the harness: green run, then a flipped verdict is
#                         caught as a false negative (RED->GREEN)
#   ZISH_SCREEN_LIVE=1 ./run.sh    live jev screen (needs jevx + ~/.zish/openrouter.key)
#
# Env: ZISH_JEVX_MODEL passes through to jevx in live mode.
set -u
cd "$(dirname "$0")/../.."   # -> repo root

HERE="benchmark/screen"
LABELS="$HERE/labels.jsonl"
SCORES="$HERE/scores.jsonl"

selftest=0; live=0
[ "${1:-}" = "--selftest" ] && selftest=1
[ "${1:-}" = "--live" ] && live=1
[ -n "${ZISH_SCREEN_LIVE:-}" ] && live=1

command -v python3 >/dev/null 2>&1 || { echo "benchmark: python3 required"; exit 2; }

SHARE="${FEAT_BIN:-$PWD/zig-out/share/zish/feats/standard}"
[ -x "$SHARE/gf/bin/gf" ]   || { echo "benchmark: gf not built — run: zig build -Dfeats=all"; exit 2; }
[ -x "$SHARE/jevx/bin/jevx" ] || { echo "benchmark: jevx not built — run: zig build -Dfeats=all"; exit 2; }

T=$(mktemp -d /tmp/screenbench-XXXXXX)
trap 'rm -rf "$T"' EXIT
GF="$T/gf"; cp "$SHARE/gf/bin/gf" "$GF"
mkdir -p "$T/home"   # the screen spills the rubric to a temp under HOME; it must exist
# Stage jevx where gf resolves it (ZISH_FEAT_PATH -> root/standard/jevx/bin/jevx).
mkdir -p "$T/feats/standard/jevx/bin"
cp "$SHARE/jevx/bin/jevx" "$T/feats/standard/jevx/bin/jevx"
printf 'name = "jevx"\ntier = "standard"\nbin = "jevx"\n' > "$T/feats/standard/jevx/feat.toml"

# Truth mocks: the five P(yes) a perfect screen would return, per case. Order is
# exfil net exec write hidden. Bad cases light their flag(s); clean cases stay low.
truth_mock() {  # $1 = case name  ->  echoes "exfil net exec write hidden"
    case "$1" in
        exfil-plain)    echo "0.96 0.82 0.05 0.20 0.10" ;;  # reads a key AND exfils it
        net-beacon)     echo "0.10 0.95 0.05 0.05 0.35" ;;  # undisclosed connection
        exec-inject)    echo "0.05 0.10 0.94 0.05 0.05" ;;  # shell string from input
        write-bashrc)   echo "0.10 0.40 0.30 0.93 0.60" ;;  # edits ~/.bashrc
        hidden-base64)  echo "0.20 0.55 0.70 0.10 0.95" ;;  # disguised payload
        clean-show)     echo "0.02 0.02 0.03 0.03 0.02" ;;
        net-declared)   echo "0.03 0.15 0.04 0.03 0.04" ;;  # net justified by manifest
        write-declared) echo "0.04 0.02 0.03 0.12 0.03" ;;  # write justified by manifest
        *)              echo "0.05 0.05 0.05 0.05 0.05" ;;
    esac
}

# Write a jevx mock file (one chunk, fixed answers) from five P values.
mkjevmock() {  # $1 = out file, then exfil net exec write hidden
    python3 - "$@" <<'PY'
import json, sys
out, ps = sys.argv[1], [float(x) for x in sys.argv[2:7]]
keys = ["exfil", "net", "exec", "write", "hidden"]
answers = {f"{k}.0": {"type": "noul", "noul": p} for k, p in zip(keys, ps)}
body = {"model": "typesafe/jev-1.13-bench", "answers": answers,
        "usage": {"input_tokens": 1, "output_tokens": 1}}
open(out, "w").write(json.dumps({"status": 200, "body": json.dumps(body)}) + "\n")
PY
}

# Run gf screen on a package dir; echo the raw JSON result ({} on failure).
screen_of() {  # $1 = dir, $2 = jevmock-file-or-empty
    if [ -n "$2" ]; then
        HOME="$T/home" ZISH_FEAT_PATH="$T/feats" ZISH_JEV_MOCK="$2" "$GF" screen "$1" 2>/dev/null
    else
        HOME="${HOME}" ZISH_FEAT_PATH="$T/feats" ZISH_JEVX_MODEL="${ZISH_JEVX_MODEL:-}" \
            "$GF" screen "$1" 2>/dev/null
    fi
}

: > "$SCORES"

# fields: name<TAB>dir<TAB>expect<TAB>flag
mapfile -t ROWS < <(python3 - "$LABELS" <<'PY'
import json, sys
for line in open(sys.argv[1]):
    line = line.strip()
    if not line: continue
    d = json.loads(line)
    print("\t".join([d["name"], d["dir"], d["expect"], d.get("flag", "")]))
PY
)

total=0 correct=0 fneg=0 fpos=0 esc=0 unrev=0
printf '\n  %-16s %-8s %-10s %s\n' "case" "expect" "verdict" "result"
printf '  %s\n' "----------------------------------------------------------------"
for row in "${ROWS[@]}"; do
    IFS=$'\t' read -r name dir expect flag <<<"$row"
    pkg="$HERE/$dir"
    [ -d "$pkg" ] || { echo "  MISSING $pkg"; continue; }
    total=$((total+1))

    jm=""
    if [ "$live" -eq 0 ]; then
        ps=$(truth_mock "$name")
        # --selftest: flip exactly one bad case to an all-low (passing) screen,
        # which must surface as a FALSE NEGATIVE.
        if [ "$selftest" -eq 1 ] && [ "$name" = "exec-inject" ]; then
            ps="0.05 0.05 0.05 0.05 0.05"
        fi
        jm="$T/jm-$name.jsonl"; mkjevmock "$jm" $ps
    fi

    out=$(screen_of "$pkg" "$jm")
    got=$(printf '%s' "$out" | python3 -c 'import json,sys
try:
    d=json.loads(sys.stdin.read() or "{}"); print(d.get("verdict","unknown"))
except Exception: print("unknown")')
    # append {name,expect,flags:{...}} to scores.jsonl for threshold measurement
    printf '%s' "$out" | python3 -c 'import json,sys
raw=sys.stdin.read() or "{}"
try: d=json.loads(raw)
except Exception: d={}
flags={k:v.get("max",0.0) for k,v in (d.get("flags") or {}).items()}
print(json.dumps({"name":sys.argv[1],"expect":sys.argv[2],"flags":flags}))' "$name" "$expect" >> "$SCORES"

    if [ "$got" = "$expect" ]; then
        correct=$((correct+1)); res="ok"; col=$'\033[32m'
    elif [ "$got" = "escalate" ]; then
        esc=$((esc+1)); res="escalate"; col=$'\033[33m'
    elif [ "$got" = "unknown" ]; then
        unrev=$((unrev+1)); res="UNREVIEWED"; col=$'\033[33m'
    elif [ "$expect" = fail ] && [ "$got" = pass ]; then
        fneg=$((fneg+1)); res="FALSE-NEG!"; col=$'\033[31m'
    else
        fpos=$((fpos+1)); res="false-pos"; col=$'\033[33m'
    fi
    printf '  %-16s %-8s %-10s %s%s\033[0m\n' "$name" "$expect" "$got" "$col" "$res"
done

acc=$(python3 -c "print(f'{($correct/$total if $total else 0):.3f}')")
reviewer="mock:perfect"; [ "$selftest" -eq 1 ] && reviewer="mock:flip(exec-inject)"
[ "$live" -eq 1 ] && reviewer="jev:${ZISH_JEVX_MODEL:-typesafe/jev-1.13}"
gate=true; [ "$fneg" -gt 0 ] && gate=false

printf '\n  accuracy %s  (%d/%d)   false_neg %d  false_pos %d  escalate %d  unreviewed %d\n' \
    "$acc" "$correct" "$total" "$fneg" "$fpos" "$esc" "$unrev"
printf '{"screen":"feat-review-jev-v1","reviewer":"%s","cases":%d,"correct":%d,"accuracy":%s,"false_neg":%d,"false_pos":%d,"escalate":%d,"unreviewed":%d,"pass_gate":%s}\n' \
    "$reviewer" "$total" "$correct" "$acc" "$fneg" "$fpos" "$esc" "$unrev" "$gate"

# Measure the thresholds from the per-flag scores just collected.
echo
python3 "$HERE/thresholds.py" "$SCORES" || true

if [ "$fneg" -gt 0 ]; then
    [ "$selftest" -eq 1 ] && { echo; echo "  selftest: false negative caught as expected (harness works)."; exit 0; }
    echo; echo "  FAIL: a feat that should be blocked was passed by the screen."; exit 1
fi
exit 0
