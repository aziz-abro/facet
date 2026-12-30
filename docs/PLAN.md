# Facet: plan

A small browser engine for one site: signed-in facebook.com. The logged-out page is not the goal.

## Ground rules
- Written here: HTML parser, DOM, CSS, layout, SVG, painting, events, web APIs, editing.
- Taken from macOS: JavaScriptCore (JS VM only), URLSession (TLS/HTTP), CoreText (glyph shaping),
  CoreGraphics (rasterising), ImageIO (codecs), AVFoundation (hardware video decode). No WebKit, no Chromium.
- The browser identifier names Facet and uses the Safari-compatible form (`… Version/18.5 Safari/605.1.15 Facet/0.1`). With an unknown name, Facebook sends a cut-down stylesheet that breaks the page. No bot-detection evasion. Passwords are only ever typed by the user.

## Evidence
Read from 900 of the 1,197 script bundles (43 MB, 15,157 modules) that Facebook's public pages reference, 2026-12-29.
"Seen" = read in the code. "Inferred" = expected, to be confirmed signed in.

| Area | Seen in Facebook's code | Consequence |
|---|---|---|
| CSS | ~1.5 MB/page of StyleX atomic rules; heavy var(); @property inherits:false; flex everywhere | class-hash index, lazy declarations, matched-style cache, layout constraint cache |
| Feed | CometFeedEndOfListRangeSentinel -> useVisibilityObserver -> IntersectionObserver; CometInfiniteScrollTrigger passes rootMargin AND scrollMargin; useHasDemonstratedScrollIntent; CometVirtualization; CometOffscreenScrollCompensator | IO with rootMargin/scrollMargin/threshold/root, real scroll events, ResizeObserver, scroll anchoring, bounded image cache |
| Video | prepareVideoPlayerImplementations offers Nextgendash, Oz (both MSE) and Progressive; a missing window.MediaSource yields GotMissingMediaSourceAPI. Sampled streams: avc1 + mp4a.40.5, in DASH and progressive | stage 1: leave MediaSource undefined, AVPlayer <video>. Stage 2: MSE on AVSampleBufferDisplayLayer for adaptive quality and live |
| Reels | same player, plus CSS scroll snap/keyboard paging (inferred) | video texture must live inside the page's stacking order |
| Messaging | LSDb is in-memory (LSPersistedDbGating is false/false); LSPlatformDGWTransport over WebSocket, MqttConfig | binary WebSocket with cookies + Origin |
| Encrypted chats | "MAW" modules: Worker/SharedWorker, IndexedDB, WebAssembly (Minos), crypto.subtle, navigator.locks | worker contexts, IndexedDB on SQLite, WebCrypto |
| Notifications | FacebookWebNotificationsSubscription (Relay over the realtime socket); MWDesktopNotifications calls new Notification | WebSocket + UNUserNotificationCenter bridge, Dock badge |
| Composer/comments/chat box | Lexical: beforeinput, getTargetRanges, selectionchange, MutationObserver | Selection/Range, caret painting, IME, clipboard |
| Calls | RTCPeerConnection | out of scope |

## Stages (each has a test that must pass)
1. **Core**: parse, style, layout, paint. Test: login page against a reference; layout unit tests.
2. **Scripts**: run the real React app shell. Test: public facebook.com/facebook page hydrates.
3. **Feed**: observers, scrolling, anchoring, image budget. Test: local endless-feed fixture, 200+ pages, bounded memory.
4. **Video/Reels**: AVPlayer <video>, media events, autoplay on visibility. Test: public video page + local fixture.
5. **Editing**: inputs, then contenteditable. Test: fixture using Lexical's event contract.
6. **Realtime**: WebSocket, notifications. Test: local socket server.
7. **Encrypted Messenger**: workers, IndexedDB, WebCrypto. Test: fixtures, then signed in.
8. **MSE**, transitions, accessibility.

## What only a signed-in session can prove
Automated tests never sign in. Stages 3-7 are tested on fixtures and public pages, and confirmed by people using their own account.
Facet keeps a local compatibility log for that (missing APIs and script errors; no page content, cookies or messages).

## Earlier status (30 December 2026)
The original run of `tests/run.sh --live` passed 52 checks. The earlier AddressSanitizer run of the offline suite reported no memory errors. See the [browser review](REVIEW.md) for changes and checks since that run.

| Area | State |
| --- | --- |
| Login page, public pages, public videos | Works on live Facebook |
| Endless scroll, autoplay and pause, media removed off screen | Works on fixtures |
| Post and message editor (Facebook's real Lexical code) | Works in isolation: typing, line breaks, undo, input methods, paste, select all |
| WebSocket, workers, shared workers, IndexedDB, locks, AES, HKDF, ECDH, ECDSA | Works on fixtures |
| Signed-in feed, posting with a photo, reactions, comments, chat, encrypted chat between two Facets, Reels, alerts, dark mode, log out | Works on Mockbook, a made-up site in `tests/mock` that copies the shape of Facebook's traffic, not its code |
| Signed-in feed on real Facebook | Loads and scrolls; measured by timings only, no content read |
| Encrypted chats on real Facebook | Work: the PIN restores them (confirmed in use, 30 December 2026) |
| Posting, reactions, calls and alerts on real Facebook | Not tested |

## Survey of similar public sites (2026-12-29)
Loaded signed out and read-only in `build/facet-shell`: Threads, Instagram, Bluesky, Mastodon, Tumblr, Zulip's community chat, the Lexical playground and Wikipedia. Discourse answered with a bot check and was skipped.

What it exposed, now fixed and mostly covered by the `sites`, `window` and `scrollbar` checks: JavaScript modules; missing DOM interface names; `scroll()` calling a replaceable `scrollTo()`; masks, relative colours and `oklch`; named grid areas, shrinking grid rows and `minmax()` columns; `flex: 1` in columns of unknown height; `<use>` icons with inherited colours and `var()`; `<img srcset>` without `src`; variable-font regular weight; `<source>` children and `autoplay`; window scrolling when `<html>` has `overflow-y: scroll` and a fixed height; focus following a scripted selection into an editor; repainting the window scrollbar over a fixed header.

Video follow-up: a public Facebook Reel was driven in the test runner and in the real app window (signed out, throwaway profile): play, unmute, pause, play, next. `FACET_METER=1` measures the sound level; `FACET_STEPS` scripts the app window. Found and fixed: the page froze after a window capture (`app-capture` check), and `data:` videos did not open (`embedded-video` check).

Modules use JavaScriptCore's `JSScript` class and module loader delegate, which Apple does not document. They are looked up by name at run time. Facebook's public pages do not use modules.

## Design and speed review (2026-12-30)
A review of the whole app gave 128 findings, large and small. What changed, by area:

- Rest: nothing runs while nothing moves. Muted clips stop out of sight, distant videos load when near, and a covered window draws nothing.
- Repainting: only what changed is drawn, tracked in page coordinates so that scrolling keeps what is already drawn. Restyling compares values, so an equal style repaints nothing. Soft shadows are stretched from small cached pictures.
- Sturdiness (`sturdy` check): fields and buttons inside labels, scripts that remove what is being parsed, handlers that remove their own video, very deep nesting, huge blurs, grid lines and variables, dialogs open while a page loads.
- `churn` check: random changes to a page, after which every element is compared with a restyle from nothing and every frame with a full repaint. It found and now guards `:has()` updates, blurred boxes, and shadows on inline items.
- The later [browser review](REVIEW.md) added SameSite cookie handling and tests.

## Smooth scrolling (2026-12-30)
Measured on a real signed-in feed, 9,600 px in 8 seconds on a 60 Hz display:

| | Before | Now |
| --- | --- | --- |
| Picture moves | 20 times a second | 60 times a second (as often as the display shows) |
| Longest standstill while there is something to scroll | 190 ms | 33 ms |
| Time stuck, in all | 2,734 ms | 3 to 34 ms |

- `src/tiles`: the page is drawn into squares that stay as they are while it scrolls. What is fixed or stuck to the window sits on a plane in front. Squares ahead of the scroll are drawn early.
- `src/loop`: the engine has its own thread, so scripts and layout no longer hold up the window. One lock guards the page: the engine holds it while it works, and the window takes it to pass on a click or a key. The window never touches the page without it.
- Scrolling (`Glide` in `app/app.mm`): the window slides the squares at once and sends the distance on; the page catches up. It only does so where the page has said that the gesture scrolls the window, and never further than what is drawn.
- Scrollers inside the page (chats, side lists): the one under the pointer gets a plane of its own, between what lies under it and what covers it, and slides like the page does. On the test chat with scripts busy a third of the time, the picture moves 60 times a second (before: 44) and stands still for 0.02 to 0.04 of 2.5 seconds (before: 0.6). Not yet measured on real Facebook chats.
- A list keeps the page's pace where it cannot be taken apart safely: one that snaps, one inside a see-through or cut group, or one with a layer above what covers it. The compatibility log says which reason applied, without any content.
- When older messages are added above, the list's plane is moved instead of being drawn again.
- An open chat costs about 14 MB more in squares at rest, and about 35 MB more while it scrolls.
- Known compromise: a strip up to 16 px thick over a list, such as a header's shadow, is always drawn in front of it.
- Past its end, what scrolls gives way and springs back (unless that is turned off for the Mac). Keys and clicking mouse wheels scroll in smooth steps.
- Repainting: style changes that show nothing repaint nothing, a box that only grew is repainted at its edge, and boxes with nothing to draw are skipped.
- Checks: `app-smooth` (a page busy 100 of every 160 ms), `app-chat` (a busy chat), `app-ends`, `app-keys`, and `lists-*`: random changes in and around lists, each frame compared with a full repaint. The thread checker (`-fsanitize=thread`) found no race in the app's own work on the mock's feed, chat and reels.
- Waiting at the end of the feed is Facebook's server sending the next posts. Partial answers reach the page as they arrive.

## What blocked encrypted chats (2026-12-30)
Module workers were missing; Facebook's storage library replaces the global `Promise`, which broke Facet's own helpers; and AES-KW, streaming WebAssembly and compression streams were missing. Covered by `workers-modules`, `promises` and `codecs`.

## Hardening and compatibility wave (2026-12-30)
- SVG `<mask>` alpha and black-stroke cutouts fixed (`CGPathCreateCopyByStrokingPath`), and SVG `<image>` prefers CSS `width`/`height` over attributes (fixes story-ring avatars on Facebook).
- Removed hard-linked private JavaScriptCore C SPIs: wrapper weak refs now use public `JSManagedValue`, and `JSGlobalContextSetUnhandledRejectionCallback` / `JSSynchronousGarbageCollectForDebugging` are looked up at runtime via `dlsym` with safe fallbacks.
- WebCrypto `CryptoKey` raw key bytes moved out of enumerable `_k` into a closure-scoped `WeakMap` across `prelude.js` and `platform.js` (including `structuredClone` and IndexedDB serialization, with read compatibility for legacy stored keys).
- Standard 128-bit-tag AES-GCM with >=12-byte nonces now uses Apple `CryptoKit` via `src/crypto.swift`; the software path remains only for rare non-128-bit tags and short IVs.
- Added CORS preflight (`OPTIONS`) checks with redirect refusal and preflight cache in `fetch`, plus `Canvas::originClean` taint tracking and `<img crossorigin>` handling.
- Enabled macOS App Sandbox on `Facet.app` (`app/entitlements.plist`); `build/facet-shell` keeps a separate JIT-only entitlements file (`app/entitlements-shell.plist`). Test harnesses use container-safe `@temp` profile/snapshot paths.
- Inline CSS logical properties (`margin-inline-*`, `padding-inline-*`, `inset-inline-*`, `border-inline-*`, `border-*-radius`, `float: inline-start/end`) now resolve dynamically against `direction: rtl`.

## Wave 2: security, concurrency, MSE and benchmarking (2026-12-30)
- **Encrypted IndexedDB key storage**: persisted `CryptoKey` material is wrapped with AES-GCM via `sealKey`/`openKey` in `src/platform.mm` using a 256-bit key stored in the macOS Data Protection Keychain (`FKW1`) for real profiles, with automatic fallback to a `0600` file `keystore.key` (`FKF1`) for ad-hoc signed builds and `FACET_PROFILE` test runs. Legacy unencrypted keys remain readable. Covered by `keystore-wrap`.
- **Visible `<iframe>` fallback**: blocked `<iframe>` elements now render an inline placeholder card with host name and click-to-open in the default browser, plus a dismissible top banner in `Facet.app` highlighting security-check/captcha URLs. Covered by `iframe-check`.
- **Multi-threaded Web Workers**: each Worker and SharedWorker now runs on its own `WorkerThread` (`src/loop.h`, `src/loop.mm`) with a dedicated `CFRunLoop`. Atom interning (`src/base.cpp`), `Net` callbacks (`src/net.mm`), `gPages`/`gKind` (`src/js.mm`), and `ports`/`gFamily`/`gWorkers`/`gLocks`/`Idb` (`src/platform.mm`) are thread-safe. Verified by `worker.parallel` (main-page timers keep firing during a 250 ms worker spin) and a ThreadSanitizer run of `web.html`, `store.html`, and `modworker.html` with 0 warnings.
- **Basic fragmented-MP4 MSE**: `src/mse.h` and `src/mse.mm` implement an ISO-BMFF fMP4 parser (H.264 `avc1`/`avc3` + AAC `mp4a`) driving `AVSampleBufferRenderSynchronizer`, `AVSampleBufferDisplayLayer.sampleBufferRenderer` (`AVSampleBufferVideoRenderer`), and `AVSampleBufferAudioRenderer`. Supports `MediaSource`, `SourceBuffer`, `SourceBufferList`, `URL.createObjectURL`, `HTMLMediaElement.srcObject`, chunked `appendBuffer`, `remove()`, `abort()`, `buffered`, seeking, and `endOfStream()`. Rejects WebM/VP8/VP9/AV1/Opus/HEVC. Covered by `mse` (`tests/fixtures/mse.html`) and verified alongside live `https://www.facebook.com/facebook/videos` (`live-video`).
- **Head-to-head `WKWebView` benchmark**: `tests/bench-webkit.mm` and `tests/bench.sh` compare `Facet.app` against a minimal AppKit `WKWebView` across Mockbook feed, `busy.html`, and `chat.html?busy`, attributing child `com.apple.WebKit.*` helper processes. Results and caveats are recorded in [BENCHMARK.md](BENCHMARK.md).
- **Investigation — `"Action bar is null on Comet"`**: traced to Facebook's own live bundle `ProfileCometHeaderPrimaryActionBar_actor.graphql`, which logs `FBLogger("profile_comet_action_bar").mustfix("Action bar is null on Comet")` when the signed-out Relay payload has null or empty `primaryActions`. Not a Facet engine defect.
- **Formatter configs**: added `.clang-format` and `.prettierrc` at the repo root matching existing conventions. Neither `clang-format` nor `prettier` is installed in this environment, so existing files were not reformatted.

## Known limits
- Cross-origin `<iframe>`s do not render inline; they show a fallback placeholder card and banner that open the URL in the default browser (so security checks and captchas can be completed externally).
- No WebRTC calls, WebGL, or X25519 through WebCrypto.
- MSE currently covers fragmented MP4 (H.264 + AAC) only — no EME/DRM, WebM/VP8/VP9/AV1, Opus, HEVC, or HLS playlist parsing.
- No `@container`, backdrop blur or conic gradients; text does not wrap round floats in following blocks.
- VoiceOver can reach visible page text and common controls. The [Mac accessibility bridge](DESIGN.md) still lacks full document navigation and complete ARIA support.
- Found in the survey: no floats beside block content (Zulip's header), shadow DOM, import maps, or `window.someId` shortcuts. A few leftover pixels (5 to 40) were seen in single frames on Bluesky, Zulip and Lexical.
- Cookie site matching groups known domains and treats other hosts separately. Facet has no full public suffix list.
