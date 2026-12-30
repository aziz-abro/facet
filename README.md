<p align="center"><img src="docs/images/icon.png" width="112" alt=""></p>
<h1 align="center">Facet</h1>
<p align="center"><b>A browser created specifically for Facebook.</b><br>Its own engine, written from scratch and tuned for one website: the feed, Messenger and Reels.</p>

<p align="center"><img src="docs/images/mac-feed.png" width="850" alt="Facet’s dark toolbar above the Mockbook feed"></p>

Every other browser has to be good at the whole web. Facet only has to be good at Facebook, so everything in it, from the layout engine to the toolbar, is built around that one site. The goal is simple: **Facebook should feel smoother and more polished here than in any general-purpose browser.**

## Why it feels different
- **Scrolling that doesn't wait.** Facebook's scripts keep a page busy. In Facet the page has its own thread, and the window keeps moving without it. On a real signed-in feed the picture moves 60 times a second on a 60 Hz display, with about 0.03 seconds of stutter in 8 seconds of scrolling.
- **Chats scroll just as freely.** A chat or side list slides by itself too, even while the page is busy, and the ends give way and spring back like everything else on a Mac.
- **Messenger included.** Your chats, with end-to-end encrypted ones restored by your PIN.
- **Video and Reels** play through the Mac's own video hardware. Clips you can't see are paused.
- **Mac controls.** Press ⌘1 to ⌘4 for Home, Reels, Messages and Notifications. Use ⌘L for a Facebook or Messenger link or a path like `/reel/123`. Press ⌘F to search, ⌘G for the next match and ⇧⌘G for the previous one. Click the zoom percentage to return to actual size.
- **A customizable toolbar.** Choose View → Customize Toolbar to add Share Page, Copy Page Address or zoom controls. Facet uses Liquid Glass on macOS 26 and later and a visual effect view on earlier systems. See [Mac design and accessibility](docs/DESIGN.md).
- **It stays on Facebook.** Links to anywhere else open in your usual browser.
- **A small native engine.** The app uses JavaScriptCore and native Mac frameworks. It ships without WebKit or Chromium.
- **Nothing extra is collected.** Facet has no analytics and no server of its own. Facebook still sees what it sees in any browser.

<p align="center"><img src="docs/images/mac-find.png" width="850" alt="Find on Page highlighting a match in a Mockbook conversation"></p>
<p align="center"><sub>The pictures show the invented test site that comes with Facet. Everyone in them is made up.</sub></p>

## Get it
You need macOS 14 or later, an Apple silicon Mac, and a recent Xcode (built with Xcode 27.3).

```bash
git clone https://github.com/aziz-abro/facet.git
cd facet
make app
cp -R Facet.app /Applications/
```

Open Facet and sign in to Facebook as you would anywhere else. To look around without an account, run `tests/try-mock.sh` after building: it opens the invented site from the pictures (needs Python 3).

## Where it stands
Version 0.1 is experimental. The [browser review](docs/REVIEW.md) describes the fixes and test coverage. This build was checked on signed-out Facebook pages and with a local test account on Mockbook. The table also includes earlier observations from signed-in use.

| | |
| --- | --- |
| **Works on Facebook** | Signing in, the feed, Messenger with encrypted chats, public pages, videos and Reels |
| **Works on the test site, less tried on Facebook** | Posting with photos, reactions, comments, notifications, fragmented-MP4 MSE (H.264/AAC) |
| **Not there yet** | Voice and video calls, DRM/WebM/AV1/HLS video, inline cross-origin `<iframe>` rendering (fallback card/banner opens externally), full VoiceOver support |

Good to know: a busy signed-in feed takes 0.8 to 1 GB of memory, nearly all of it Facebook's own scripts. See [docs/BENCHMARK.md](docs/BENCHMARK.md) for a head-to-head comparison against `WKWebView` on local workloads.

## How it works
The engine is written in C++, Objective-C++, JavaScript and Swift.

| | |
| --- | --- |
| `src/html`, `dom`, `css`, `style`, `layout` | From Facebook's markup to boxes, with fast paths for its thousands of one-rule classes |
| `src/paint`, `tiles` | Draws the page in squares that are kept and slid while scrolling, with a layer of their own for chats |
| `src/loop` | The engine's own thread, and the lock that keeps the window safe from it |
| `src/js`, `platform`, `prelude.js` | Web APIs: events, workers, IndexedDB, WebCrypto, WebSocket and more |
| `src/media`, `src/mse` | Progressive video, sound, and fragmented-MP4 Media Source Extensions (H.264 + AAC) |
| `app/` | The Mac app |

HTML, CSS, layout, painting, SVG, DOM, events, web APIs, editing, workers and IndexedDB are written here. macOS provides JavaScriptCore (which runs scripts), URLSession, CoreText, CoreGraphics, ImageIO, AVFoundation, SQLite, CommonCrypto and Security.

[docs/PLAN.md](docs/PLAN.md) has the research, the measurements and the known limits. [docs/BENCHMARK.md](docs/BENCHMARK.md) has the `WKWebView` benchmark results and methodology.

## Contributing
Bug reports and pull requests are welcome. Please leave names, messages and other personal details out of reports.

- `make` builds the app and `build/facet-shell`, a command-line runner for tests.
- `tests/run.sh` runs the checks. Add `--live` to include public Facebook pages.
- Help ▸ Show Compatibility Log shows missing features and script error categories. New entries omit page text and stack traces.

The sandboxed app keeps its profile under `~/Library/Containers/local.facet.browser/Data/Library/Application Support/Facet/`. macOS also manages network caches and cookies in the app container. Use **Facet ▸ Sign Out and Remove Data…** to clear the local profile, including stored chat keys. You may need your Messenger PIN to restore chats after signing back in.

Builds from before the sandbox kept their data in `~/Library/Application Support/Facet`, `~/Library/Caches/local.facet.browser` and `~/Library/HTTPStorages/local.facet.browser*`. It is not carried over: sign in once more after updating. The old folders still hold the old sign-in and chat keys, and the menu command does not reach them, so delete them once your chats are back.

## Licence
[MIT](LICENSE)

Facet is an independent project. It is not affiliated with, endorsed by or sponsored by Meta. Facebook, Messenger and Reels are Meta's names, used here only to say what Facet is for.
