# Facet on the Mac

The toolbar keeps the current site visible while the feed, chat or video gets the rest of the window. Both screenshots show the bundled fictional Mockbook site.

<img src="images/mac-feed.png" width="820" alt="The toolbar matches the dark background of the feed header.">

## A single place for the page address and search

Apple’s [toolbar guidance](https://developer.apple.com/design/human-interface-guidelines/toolbars) and [AppKit session](https://developer.apple.com/videos/play/wwdc2025/310/) informed the placement and grouping of controls. Back, Forward and Reload sit together on the left. The host has priority over the page title in the middle. Home, Reels, Messages and Notifications sit together on the right. View → Customize Toolbar offers sharing, address copying and zoom.

| Action | Shortcut or control |
| --- | --- |
| Open a Facebook or Messenger link | ⌘L or click the site name |
| Jump to Home, Reels, Messages or Notifications | ⌘1 through ⌘4 |
| Find on Page | ⌘F |
| Move between matches | Return and Shift-Return in Find, or ⌘G and ⇧⌘G |
| Dismiss the active field | Escape |
| Restore actual size | ⌘0 or click the zoom percentage |

Find and the link editor occupy the same space as the address. If the toolbar disappears, a temporary field keeps the edit in progress. The page menu remains available during loading. A spinner appears after 220 ms, so fast loads avoid a flash.

<img src="images/mac-find.png" width="820" alt="The inline Find field counts matches while the chat remains visible underneath.">

## Materials and movement

Following Apple’s [materials guidance](https://developer.apple.com/design/human-interface-guidelines/materials) and [Meet Liquid Glass](https://developer.apple.com/videos/play/wwdc2025/219/), Facet uses regular glass for controls and leaves page content intact. On macOS 26 and later the page control uses AppKit’s `NSGlassEffectView`. Earlier releases use `NSVisualEffectView`. The title bar borrows a color from the top edge of the page. Mirroring the page itself in early tests repeated a profile picture behind the window buttons.

Apple’s [motion guidance](https://developer.apple.com/design/human-interface-guidelines/motion) informed the short transitions and interruptible scrolling. Facet carries fractional trackpad movement between frames. A new scroll can interrupt an old one, including inside a chat. The renderer adjusts how much time it spends drawing tiles to the next display deadline. A covered window pauses that work.

## Accessibility and checks

Reduce Motion, Reduce Transparency and Increase Contrast affect the controls and reach the page through CSS media queries and `matchMedia`. With Reduce Motion, a static loading indicator replaces the spinner. The accessibility bridge supplies visible text, headings and common controls to macOS. It checks that a control is still live before acting and withholds password values. The list is limited to the viewport. Complex ARIA relationships and full document navigation are incomplete.

A clean build passed 72 named checks plus the pixel comparison with `tests/run.sh --live`. The native window check covers a 560-point window, keyboard focus, Find, zoom, the toolbar disappearing during an edit, accessibility roles and password redaction. The live checks use signed-out Facebook pages. Signed-in scenarios use Mockbook. The checks do not measure a speed advantage over other apps. Full VoiceOver navigation, older macOS materials and a real signed-in Facebook session still need hands-on verification.
