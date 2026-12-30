#!/usr/bin/env bash
# Head-to-head benchmark: Facet.app vs WKWebView (build/bench-webkit)
# Runs 3 sequential local workloads with accurate process-tree memory & CPU attribution.
set -euo pipefail
cd "$(dirname "$0")/.."

OUT=$(mktemp -d)
PIDS=()
cleanup() {
  for p in "${PIDS[@]:-}"; do
    [[ -n "$p" ]] && kill "$p" 2>/dev/null || true
  done
  rm -rf "$OUT"
}
trap cleanup EXIT

echo "Compiling build/bench-webkit..."
clang++ -std=c++2b -Os -fobjc-arc tests/bench-webkit.mm -framework AppKit -framework WebKit -o build/bench-webkit

if [[ ! -x Facet.app/Contents/MacOS/Facet ]]; then
  echo "Facet.app not built; run make first." >&2
  exit 1
fi

PORT_F=18880
PORT_M=18881
python3 tests/server.py "$PORT_F" > "$OUT/srv-f.log" 2>&1 & PIDS+=($!)
python3 tests/mock/server.py "$PORT_M" > "$OUT/srv-m.log" 2>&1 & PIDS+=($!)
sleep 0.6

echo "=== Environment ==="
sw_vers
sysctl -n machdep.cpu.brand_string
echo "RAM: $(( $(sysctl -n hw.memsize) / 1024 / 1024 / 1024 )) GB"
echo ""

# Helper: measure total RSS (MB), Physical footprint (MB) and cumulative CPU seconds for given PIDs.
measure_pids() {
  python3 - "$@" <<'PY'
import re, subprocess, sys

pids = [p for p in sys.argv[1:] if p.isdigit()]
if not pids:
    print("rss=0.0 fp=0.0 cpu=0.00 count=0")
    sys.exit(0)

rss_kb = 0.0
cpu_s = 0.0
alive = []
for p in pids:
    try:
        out = subprocess.check_output(["ps", "-o", "rss=,cputime=", "-p", p], text=True, stderr=subprocess.DEVNULL).strip()
    except subprocess.CalledProcessError:
        continue
    if not out:
        continue
    parts = out.split()
    rss_kb += float(parts[0])
    # cputime format: [[DD-]HH:]MM:SS.cc
    t = parts[1]
    days = 0
    if "-" in t:
        d, t = t.split("-", 1)
        days = int(d)
    segs = [float(x) for x in t.split(":")]
    if len(segs) == 3:
        sec = segs[0]*3600 + segs[1]*60 + segs[2]
    elif len(segs) == 2:
        sec = segs[0]*60 + segs[1]
    else:
        sec = segs[0]
    cpu_s += days*86400 + sec
    alive.append(p)

fp_mb = 0.0
for p in alive:
    got = False
    try:
        out = subprocess.check_output(["footprint", "-p", p], text=True, stderr=subprocess.DEVNULL)
        m = re.search(r"phys_footprint:\s+([0-9.]+)\s+([KMGB]+)", out)
        if m:
            v, u = float(m.group(1)), m.group(2)
            fp_mb += v / 1024 if u == "KB" else v * 1024 if u == "GB" else v / (1024*1024) if u == "B" else v
            got = True
    except Exception:
        pass
    if not got:
        try:
            out = subprocess.check_output(["vmmap", "-summary", p], text=True, stderr=subprocess.DEVNULL)
            m = re.search(r"Physical footprint:\s+([0-9.]+)([KMG])", out)
            if m:
                v, u = float(m.group(1)), m.group(2)
                fp_mb += v / 1024 if u == "K" else v * 1024 if u == "G" else v
        except Exception:
            pass

print(f"rss={rss_kb/1024:.1f} fp={fp_mb:.1f} cpu={cpu_s:.3f} count={len(alive)}")
PY
}

# Helper: list all current com.apple.WebKit.* PIDs
wk_pids() {
  pgrep -f 'com\.apple\.WebKit\.' 2>/dev/null | sort -u || true
}

# Run one WKWebView workload
run_webkit() {
  local name="$1" url="$2" click="${3:-}" target="${4:-}"
  local log="$OUT/wk-$name.log"
  local pre="$OUT/wk-pre-$name.txt"
  wk_pids > "$pre"

  local t0=$(python3 -c 'import time; print(time.monotonic())')
  BENCH_URL="$url" BENCH_WAIT=11 BENCH_CLICK="$click" BENCH_SCROLL=1 BENCH_SCROLL_DELAY=1.2 BENCH_SCROLL_TARGET="$target" \
    build/bench-webkit > "$log" 2>&1 &
  local hpid=$!

  sleep 5.2
  # Attribute helpers newly spawned since pre-launch snapshot plus direct children.
  local post="$OUT/wk-post-$name.txt"
  { wk_pids; pgrep -P "$hpid" 2>/dev/null || true; } | sort -u > "$post"
  local helpers
  helpers=$(comm -13 "$pre" "$post" | tr '\n' ' ')
  local all_pids="$hpid $helpers"
  local m1 m2
  m1=$(measure_pids $all_pids)
  sleep 5.0
  m2=$(measure_pids $all_pids)

  wait "$hpid" 2>/dev/null || true
  local cpu_pct
  cpu_pct=$(python3 -c "import re; c1=float(re.search(r'cpu=([0-9.]+)', '$m1').group(1)); c2=float(re.search(r'cpu=([0-9.]+)', '$m2').group(1)); print(f'{(c2-c1)/5.0*100:.1f}%')")
  local load_ms scroll_line
  load_ms=$(grep '^load_ms ' "$log" | tail -1 | awk '{print $2}' || echo "n/a")
  scroll_line=$(grep '^scroll ' "$log" | tail -1 || echo "scroll n/a")
  echo "[WKWebView] $name: load=${load_ms}ms | mem($m2) | idle_cpu_5s=$cpu_pct | $scroll_line | helpers=[$helpers]"
}

# Run one Facet.app workload
run_facet() {
  local name="$1" url="$2" steps="$3" js="${4:-}"
  local log="$OUT/ft-$name.log"
  local prof="@temp/bench-$name"

  FACET_PROFILE="$prof" FACET_ALLOW_LOCAL=1 FACET_URL="$url" FACET_WAIT=11 \
    FACET_SNAPSHOT="@temp/bench-$name.png" \
    FACET_JS="$js" FACET_STEPS="$steps" \
    Facet.app/Contents/MacOS/Facet > "$log" 2>&1 &
  local fpid=$!

  sleep 5.2
  local m1 m2
  m1=$(measure_pids "$fpid")
  sleep 5.0
  m2=$(measure_pids "$fpid")

  wait "$fpid" 2>/dev/null || true
  local cpu_pct
  cpu_pct=$(python3 -c "import re; c1=float(re.search(r'cpu=([0-9.]+)', '$m1').group(1)); c2=float(re.search(r'cpu=([0-9.]+)', '$m2').group(1)); print(f'{(c2-c1)/5.0*100:.1f}%')")
  local roll_line state_line
  roll_line=$(grep '^roll:' "$log" | tail -1 || echo "roll: n/a")
  state_line=$(grep '^frames ' "$log" | tail -1 || echo "frames n/a")
  echo "[Facet.app] $name: mem($m2) | idle_cpu_5s=$cpu_pct | $roll_line | $state_line"
}

echo "=== Running Benchmarks (sequential, no contention) ==="
run_facet  "mock-feed" "http://127.0.0.1:$PORT_M/login?next=/" $'0.5 js document.querySelector(\'button[value=ada]\')?.click()\n1.8 roll 10 180'
run_webkit "mock-feed" "http://127.0.0.1:$PORT_M/login?next=/" "button[value=ada]" ""

run_facet  "busy-page" "http://127.0.0.1:$PORT_F/busy.html" "1.5 roll 10 180"
run_webkit "busy-page" "http://127.0.0.1:$PORT_F/busy.html" "" ""

run_facet  "busy-chat" "http://127.0.0.1:$PORT_F/chat.html?busy" "1.5 roll 10 180 600 400"
run_webkit "busy-chat" "http://127.0.0.1:$PORT_F/chat.html?busy" "" ".log"

echo ""
echo "Done."
