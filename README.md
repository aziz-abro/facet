# Facet

A small macOS browser with its own engine, built for Facebook. Not affiliated with Meta.

- `make` builds `Facet.app` and `build/facet-shell` (a command-line runner for tests).
- `tests/run.sh` runs the checks; add `--live` to include public Facebook pages.
- `tests/try-mock.sh` opens a made-up signed-in site in Facet. No account needed.
- `docs/PLAN.md` has the research, stages, status and known limits.

Written here: HTML, CSS, layout, painting, SVG, DOM, events, web APIs, editing, workers and IndexedDB. From macOS: JavaScriptCore (runs scripts), URLSession, CoreText, CoreGraphics, ImageIO, AVFoundation, SQLite, CommonCrypto and Security. No WebKit or Chromium.

Facet keeps its data in `~/Library/Application Support/Facet`, with macOS's own web cache and cookies in `~/Library/Caches/local.facet.browser` and `~/Library/HTTPStorages/local.facet.browser*`. `compatibility.log` there lists missing web features and script errors, with addresses, ids and long text removed.
