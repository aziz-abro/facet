# Facet vs `WKWebView` Benchmark

Measured locally on **2026-12-30** with [bench.sh](../tests/bench.sh) and [bench-webkit.mm](../tests/bench-webkit.mm).

## Environment
- **Hardware**: Apple M2 Pro, 32 GB RAM
- **OS**: macOS 27.2.1 (Build `26B131`)
- **Display**: 60 Hz
- **Engines**:
  - `Facet.app` (single-process sandboxed build, `make -j8`)
  - `build/bench-webkit` (minimal 1280×860 AppKit `NSWindow` hosting `WKWebView` with `WKWebsiteDataStore.nonPersistentDataStore`)

## Methodology
Each workload runs sequentially (no parallel test contention) against local HTTP servers (`tests/server.py` on `:18880` and `tests/mock/server.py` on `:18881`) for 11 seconds:
1. **Scroll smoothness**:
   - `Facet.app` uses its built-in display-link scroll driver (`roll 10 180`: 10 px/tick, 180 ticks = ~1.5 s at 120 Hz ticks), reporting picture updates/s, frames stuck `>17 / >33 / >50 / >100 ms`, longest standstill, and total stuck ms.
   - `WKWebView` drives scrolling from `requestAnimationFrame` (`scrollBy(0, 10)` on `window` or `.log` for 3.0 s), reporting `rAF` fps, p50/p95/worst frame gap, and count of gaps `>17 / >33 / >50 ms`.
2. **Memory attribution**:
   - `Facet.app` is a single process (`count=1`).
   - `WKWebView` runs out-of-process. `tests/bench.sh` snapshots existing `com.apple.WebKit.*` PIDs immediately before launch and attributes every newly spawned `com.apple.WebKit.*` helper (plus direct children via `pgrep -P`) to the run (`count=4`: host + 3 WebKit helper processes).
   - Both RSS (`ps -o rss=`) and Physical footprint (`footprint -p` with `vmmap -summary` fallback) are summed across all attributed PIDs.
3. **Idle / steady-state CPU**:
   - Cumulative `cputime` is sampled across all attributed PIDs over a 5.0-second window after scrolling ends (`t=5.2s` to `t=10.2s`), normalized to single-core percent (`Δcpu / 5.0 × 100%`).

## Results (Run: `./tests/bench.sh`)

| Workload | Engine | Procs | RSS (MB) | Phys Footprint (MB) | Window CPU (5s) | Scroll Rate | Gaps >17 / >33 / >50 ms | Worst / Longest Gap |
| --- | --- | ---: | ---: | ---: | ---: | ---: | --- | ---: |
| **mock-feed** (Mockbook feed) | `Facet.app` | 1 | 180.0 | **92.0** | 0.2% | **60 / s** | 1 / 1 / 0 | 33 ms (stuck 17 ms) |
| **mock-feed** (Mockbook feed) | `WKWebView` | 4 | 182.0 | 93.7 | 1.4% | n/a\* | n/a\* | n/a\* |
| **busy-page** (`busy.html`, 100/160 ms JS spin) | `Facet.app` | 1 | 138.4 | **73.0** | 63.8% | **58 / s** | 1 / 1 / 1 | 83 ms (stuck 67 ms) |
| **busy-page** (`busy.html`, 100/160 ms JS spin) | `WKWebView` | 4 | 158.8 | 108.3 | 63.0% | 29.2 fps | 21 / 19 / 19 | 117 ms (p95: 114 ms) |
| **busy-chat** (`chat.html?busy`, inner `.log` scroller) | `Facet.app` | 1 | 137.6 | **71.0** | 31.2% | **60 / s** | 1 / 1 / 0 | 33 ms (stuck 17 ms) |
| **busy-chat** (`chat.html?busy`, inner `.log` scroller) | `WKWebView` | 4 | 173.5 | 100.3 | 30.2% | 46.7 fps | 16 / 15 / 15 | 78 ms (p95: 71 ms) |

- \* On `mock-feed`, `WKWebView` clicked `button[value=ada]` after `didFinishNavigation` on `/login?next=/`; its second navigation callback reported `load=160.2ms` but did not complete the scroll probe before exit (an earlier run before the `return new Promise` fix measured `load=1033.9ms`, RSS `242.5 MB`, physical footprint `151.8 MB`, 5 s CPU `7.8%`).
- `WKWebView` navigation load times recorded by `didFinishNavigation`: `busy-page` `143.6 ms`, `busy-chat` `164.2 ms`.
- On `busy-page` and `busy-chat`, the high 5 s window CPU (~63% and ~30%) is expected because those fixtures intentionally spin the JS main thread continuously to stress scrolling under load.

## Key Takeaways
- **Scrolling under main-thread JS contention** is where Facet's separate engine thread and tiled layer compositor show the clearest win:
  - `busy-page`: `Facet.app` stayed at **58 / s** (1 frame >50 ms) vs `WKWebView` dropping to **29.2 fps** (19 frames >50 ms, p95 `114 ms`).
  - `busy-chat`: `Facet.app` stayed at **60 / s** (0 frames >50 ms) vs `WKWebView` dropping to **46.7 fps** (15 frames >50 ms, p95 `71 ms`).
- **Memory footprint**: on the two fully comparable busy workloads, single-process `Facet.app` used **29–33% less physical footprint** (`73.0` vs `108.3 MB` on `busy-page`, `71.0` vs `100.3 MB` on `busy-chat`) than `WKWebView` plus its 3 `com.apple.WebKit.*` helper processes.

## Caveats
- **`WKWebView` ≠ full `Safari.app`**: `bench-webkit` uses a bare AppKit window with an ephemeral `WKWebsiteDataStore` (no tabs, extensions, bookmarks, iCloud sync, or content blockers). Full Safari has additional browser chrome and processes.
- **Scroll driver difference**: `Facet.app` measures compositor plane movement directly via `CADisplayLink` while injecting wheel-like ticks (`roll`), whereas `WKWebView` measures `requestAnimationFrame` callback intervals during programmatic `scrollBy` — WebKit's compositor may update scrolling asynchronously on the GPU process independently of `rAF` in real trackpad gestures.
- **Synthetic local workloads**: these fixtures isolate scroll smoothness and baseline process footprint. They do not measure signed-in `facebook.com` JS heap size (where Facebook's own bundles account for ~0.8–1.0 GB in either engine) or full browser feature parity.
- **Re-running**: run `./tests/bench.sh` on an otherwise idle Mac.
