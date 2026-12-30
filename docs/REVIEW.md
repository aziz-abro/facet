# Facet browser review

Reviewed on 30 December 2026 for the Mac app and its command-line engine.

**The most disruptive failure was a blank page after navigating away from a slow load.** In the original build, opening a second page while the first waited on a blocking script left the second document in `loading`, with no title or layout boxes. The original offline suite passed despite that failure. The new `interrupted` check reproduces the timing and verifies that the replacement document finishes.

## Findings and fixes

| Area | What went wrong | Change and regression coverage |
| --- | --- | --- |
| Navigation | An unfinished parser could block its successor. Canceled Back operations could move the history cursor. Encoded anchors missed their targets. | Cancel old resource loads, reset the parser, and move the cursor when the document commits. Restore scroll position and fire fragment events in order. Covered by `interrupted`, `interrupted-back`, `history`, and `referrer`. |
| Cookies and links | The system networking layer lacked the initiating page's site context. Requests could carry more referrer information than needed. | Apply cookie policy on each hop, including WebSocket setup, and limit cross-origin referrers to the origin. Check destinations before submitting a form. Covered by `cookies`, `referrer`, `guard`, and `app-address`. |
| Script and image loading | Requests with different access settings shared cache entries. Concurrent script tags could report successful loads even after the first consumer emptied the source. | Separate requests by destination and access mode. Keep source alive for all pending consumers. Ignore stale image callbacks and preserve canvas access rules. Covered by `script-modes` and `image-modes`. |
| Local data | Sign-out depended on a timer. Old work could run during the delay. Some script errors could include page text in the diagnostic log. | Stop the document, cancel requests, close databases, and clear session state before reopening Facebook. Report removal failures. Log error categories and feature names. The `app-session` check uses a disposable profile and an open database. |
| Feed and chat | Visibility thresholds could be missed. Overlapping observers could duplicate events. Worker startup failures and aborted database transactions could leave resources busy. | Correct observer delivery and request cancellation, release failed workers and ports, and roll back failed writes. Covered by `observers`, `worker-lifecycle`, `storage-restart`, and the Mockbook chat tests. |
| Editing | Undo could lose the selection or cross field boundaries. Composition and length limits could split text incorrectly. | Preserve selection and cancellation, group composition edits, and respect Unicode boundaries. Covered by `edit-history`, `editing`, and `app-keys`. |
| Reels and rendering | A paused clip could resume on becoming visible. Media callbacks could outlive the element. Clipped or transformed content could disagree with hit testing. Fonts accumulated across documents. | Recheck playback and element state after callbacks, correct buffer cleanup and seeking, align painting with hit tests, and release document fonts after layout teardown. Covered by `mse-lifecycle`, `mock-reels`, `geometry`, repaint checks, and pixel comparisons. |

The old test runner could exit successfully after a failed assertion, a timeout, or a JavaScript exception. The runner now returns an error for those cases. The `cli-status` test checks its exit codes directly. Native app checks also require a successful process exit.

## Mac controls

The [Mac design update](DESIGN.md) moves link entry and Find into the toolbar and adds coverage for scrolling, keyboard focus and accessibility.

- **⌘L** opens a Facebook or Messenger link. A path such as `/reel/123` opens on Facebook. The Open button stays disabled for unsupported destinations.
- **⌘1–4** select Home, Reels, Messages, and Notifications. Facet uses a matching visible link when the site offers one, allowing its router to preserve page state.
- Hovering over a wrapped outbound link previews its destination host. The original link still opens in the default browser.
- Sign-out defaults to Cancel. The unsaved-work prompt defaults to Stay. Test profiles do not request macOS notification permission.

## Verification and limits

Run `tests/run.sh` for local checks. Run `tests/run.sh --live` to include three signed-out Facebook checks. This review passed 69 named checks plus the pixel comparison. The live checks confirm a password field on the login page, a heading and navigation on a public page, and a public video advancing beyond one second. Mockbook supplies the signed-in feed, posts, reactions, encrypted chat, and Reels scenarios.

No personal account was used. Live sign-in, account checkpoints, PIN recovery, posting, real notification delivery, and deletion of production Keychain items remain unverified in this review. Earlier signed-in observations are recorded separately in [the project history](PLAN.md). The checks establish functional behavior on the tested paths. They do not establish browser-wide security or a performance advantage.

Facet still has one active window and a shared font registry. The cookie implementation recognizes a short list of related site domains and treats unfamiliar hosts separately. It lacks a full public suffix list. Cross-origin frames use a fallback. VoiceOver exposes visible text and common controls in a flat list. Calls are unsupported. Media Source Extensions support fragmented MP4 with H.264 and AAC. Facebook can change its scripts and media formats independently of a Facet release.
