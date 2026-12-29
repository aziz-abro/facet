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

## Status (30 December 2026)
Checked with `tests/run.sh --live`: all 52 pass. Memory-checked (AddressSanitizer) runs of the offline checks found no memory errors.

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
- Not done: cookies do not store SameSite; the app is not sandboxed.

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

## Known limits
- Frames (`<iframe>`) load nothing, so security checks and captchas shown in a frame will not appear.
- No WebRTC calls, WebGL, Media Source streaming (progressive video is used), or X25519 through WebCrypto.
- Workers have their own heap but share the engine's thread.
- No `@container`, backdrop blur or conic gradients; text does not wrap round floats in following blocks.
- VoiceOver gets the page text only, not its structure.
- Found in the survey: no floats beside block content (Zulip's header), shadow DOM, import maps, or `window.someId` shortcuts. A few leftover pixels (5 to 40) were seen in single frames on Bluesky, Zulip and Lexical.
- Ordinary Bluesky videos do not play: the site needs Media Source streaming. Its GIF clips play.
