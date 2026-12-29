<p align="center"><img src="docs/images/icon.png" width="112" alt=""></p>
<h1 align="center">Facet</h1>
<p align="center"><b>A browser created specifically for Facebook.</b><br>Its own engine, written from scratch and tuned for one website: the feed, Messenger and Reels.</p>

<p align="center"><img src="docs/images/feed.png" width="850" alt="The feed in Facet"></p>

Every other browser has to be good at the whole web. Facet only has to be good at Facebook, so everything in it, from the layout engine to the toolbar, is built around that one site. The goal is simple: **Facebook should feel smoother and more polished here than in any general-purpose browser.**

## Why it feels different
- **Scrolling that doesn't wait.** Facebook's scripts keep a page busy. In Facet the page has its own thread, and the window keeps moving without it. On a real signed-in feed the picture moves 60 times a second on a 60 Hz display, with about 0.03 seconds of stutter in 8 seconds of scrolling.
- **Chats scroll just as freely.** A chat or side list slides by itself too, even while the page is busy, and the ends give way and spring back like everything else on a Mac.
- **Messenger included.** Your chats, with end-to-end encrypted ones restored by your PIN.
- **Video and Reels** play through the Mac's own video hardware. Clips you can't see are paused.
- **A real Mac app.** Home, Reels, Messages and Notifications are in the toolbar (⌘1 to ⌘4), with notifications, an unread count in the Dock, dark mode, zoom and find in page.
- **It stays on Facebook.** Links to anywhere else open in your usual browser.
- **Tiny.** The whole app is 1.4 MB. There is no WebKit and no Chromium inside.
- **Nothing extra is collected.** Facet has no analytics and no server of its own. Facebook still sees what it sees in any browser.

<p align="center"><img src="docs/images/chat.png" width="850" alt="A chat in Facet"></p>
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
This is version 0.1: young, but usable.

| | |
| --- | --- |
| **Works on Facebook** | Signing in, the feed, Messenger with encrypted chats, public pages, videos and Reels |
| **Works on the test site, less tried on Facebook** | Posting with photos, reactions, comments, notifications |
| **Not there yet** | Voice and video calls, live and adaptive-quality video, security checks and captchas shown in a frame, full VoiceOver support |

Good to know: a busy signed-in feed takes 0.8 to 1 GB of memory, nearly all of it Facebook's own scripts. Facet has not been benchmarked against other browsers yet; measurements are welcome.

## How it works
About 8,800 lines of C++, Objective-C++ and JavaScript.

| | |
| --- | --- |
| `src/html`, `dom`, `css`, `style`, `layout` | From Facebook's markup to boxes, with fast paths for its thousands of one-rule classes |
| `src/paint`, `tiles` | Draws the page in squares that are kept and slid while scrolling, with a layer of their own for chats |
| `src/loop` | The engine's own thread, and the lock that keeps the window safe from it |
| `src/js`, `platform`, `prelude.js` | Web APIs: events, workers, IndexedDB, WebCrypto, WebSocket and more |
| `src/media` | Video and sound |
| `app/` | The Mac app |

HTML, CSS, layout, painting, SVG, DOM, events, web APIs, editing, workers and IndexedDB are written here. macOS provides JavaScriptCore (which runs scripts), URLSession, CoreText, CoreGraphics, ImageIO, AVFoundation, SQLite, CommonCrypto and Security.

[docs/PLAN.md](docs/PLAN.md) has the research, the measurements and the known limits.

## Contributing
Bug reports and pull requests are welcome. Please leave names, messages and other personal details out of reports.

- `make` builds the app and `build/facet-shell`, a command-line runner for tests.
- `tests/run.sh` runs the checks. Add `--live` to include public Facebook pages.
- Help ▸ Show Compatibility Log lists web features that were missing and script errors, with addresses, ids and long text removed.

Your data stays on your Mac: in `~/Library/Application Support/Facet`, `~/Library/Caches/local.facet.browser` and `~/Library/HTTPStorages/local.facet.browser*`. "Sign Out and Remove Data…" in the Facet menu clears it.

## Licence
[MIT](LICENSE)

Facet is an independent project. It is not affiliated with, endorsed by or sponsored by Meta. Facebook, Messenger and Reels are Meta's names, used here only to say what Facet is for.
