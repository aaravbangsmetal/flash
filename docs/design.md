# Design

Flash should feel like Apple made it. When in doubt, do what macOS does.

## Rules

1. **System controls only.** Use AppKit and SwiftUI controls for buttons, toggles, pickers, text fields, forms, sidebars and menus. Don't draw your own control.
2. **System materials only.** Use Liquid Glass (`glassEffect`) and the system materials for surfaces. Don't make your own blur, gradient, shadow or border. The exceptions are the notch shape, which is solid black so it joins the hardware notch (see [D6](decisions.md#d6-the-notch-is-home)), and Flash's cursor, which has a contrasting outline and a soft shadow so it reads on any background, as a pointer must.
3. **System type and symbols.** SF Pro through text styles (`.body`, `.headline`…), never fixed point sizes. Icons are SF Symbols.
4. **System colours.** The accent colour and semantic colours (`.primary`, `.secondary`, `.red`…). Never a hex value. User style requests pick from system colours only.
5. **Tokens, not numbers.** Every size, spacing, radius and duration comes from `Design/Tokens.swift`. A new token is documented on this page in the same pull request.
6. **Standard motion.** SwiftUI springs (`.smooth`, `.snappy`, `.bouncy`) with token durations. With Reduce Motion on, spring and fly animations become cross-fades.
7. **Accessibility settings win.** Increase Contrast, Reduce Transparency, Reduce Motion, larger text and VoiceOver all work everywhere, and no style request can override them.
8. **Original.** Don't copy another product's shapes, cursor, colours, sounds or wording. See [CONTRIBUTING](../CONTRIBUTING.md#originality).

## The notch

The notch is a borderless, non-activating panel at status-bar level. It sits on every Space and over full-screen apps, and screen captures can't see it.

| State | Size and content |
|---|---|
| `idle` | Closed: a pure black shape exactly the size of the hardware notch, so nothing shows. The pill hides. |
| `listening` | Notch width + `notch.earWidth` on each side; live voice level on the right; a small Flash glyph on the left |
| `thinking` | Same size; the glyph pulses and a shimmer travels along the lower edge |
| `acting` | Grows down into a card (`notch.cardWidth`): the request on top, then steps with live status, then the route and a Stop button |
| `speaking` | The card shows the answer as it streams |
| `confirm` | The question with Deny (Esc) and Allow (⌘↩), always full size. It appears at the target, next to Flash's cursor; the notch card asks only when there's no target or it's off screen. |

- **Geometry comes from the screen.** The notch's width and height are read from `NSScreen.auxiliaryTopLeftArea`, `auxiliaryTopRightArea` and `safeAreaInsets`. They are never hardcoded per Mac model.
- **Shape:** the top edge joins the screen edge. Each top corner is a concave fillet (`notch.earRadius`) that leaves the menu bar edge tangentially and turns straight down, so the shape flows out of the hardware. The fillets start at zero when closed, so the closed shape never spills past the notch. The bottom corners are continuous-curvature rounded corners: `notch.closedCornerRadius` closed, `notch.restCornerRadius` at rest and `notch.cornerRadius` as a card.
- **No notch:** on Macs without one, and on external displays, the same shape floats at the top centre, below the menu bar, as a glass pill: a capsule at rest and a rounded card when open.
- **Transitions:** one persistent shape springs its frame and corner radii between states with `.smooth(duration: notch.morphDuration, extraBounce: notch.morphBounce)`. A single shape is used instead of a `matchedGeometryEffect` between views because it lets the fillet and corner radii animate too. Content fades in after `notch.contentDelay` and fades out over `notch.contentFadeOut`, before the shape closes. The panel stays up for `notch.closeHold` after idle so the close morph finishes.
- **Accessibility:** with Reduce Motion, states cross-fade in place and the voice level, shimmer and pulses hold still. With Increase Contrast, secondary text becomes primary and the pill gets a separator-colour hairline. With Reduce Transparency, the pill is the opaque window background.

## Flash's cursor

- **Look:** its own arrow pointer: a sharp tip, a straight left edge, a long diagonal to the wing and an angled tail, with the other corners softened. It's filled with the accent colour, has a white outline drawn inside the silhouette, and casts a soft shadow, so it reads on light, dark and coloured content.
- **Hotspot:** the tip is the hotspot. Drawing the pointer at a target puts the tip exactly on the target point.
- **Size:** the system arrow's height as AppKit reports it (`NSCursor.arrow`), times `cursor.systemScale` so it's slightly smaller than yours, times the Look › cursor size setting. If AppKit reports no size, `cursor.size` is used. The SDK doesn't expose the accessibility pointer size setting.
- **Label:** a small glass capsule next to it says what's about to happen ("Click Send", "Typing…"). It's measured, centred on the pointer's body, flips to the left near the right edge, and always stays inside the display's visible frame, clear of the menu bar, notch and Dock.
- **Flight:** a gentle curve to the target, taking 250–400 ms depending on distance. It always arrives before the action.
- **Click:** an accent-coloured ring with a faint fill spreads out from the click point and fades.
- **Idle:** it rests beside your pointer and follows it loosely.
- **Overlay:** one see-through, click-through window per display, which screen captures can't see.

## Drawing and on-screen text

- **Marks:** arrow, circle, box, highlight and text. Their stroke widths and sizes are tokens, and their colours are system colours. Arrows have a filled head. Strokes and text sit on a soft halo in the window background colour (`marks.haloWidth`, `marks.haloOpacity`) so they read on busy content.
- **Lifetime:** marks fade after `marks.lifetime` unless they're pinned.
- **Restyling:** "bigger", "make it red" or "move that left" edit marks in place.
- **Answers near the cursor:** a glass card with text-style sizes `s`, `m`, `l` or `xl`. It's measured and placed below and to the right of its anchor, moving left or above when there's no room, and always stays inside the visible frame.
- **Confirmations at the target:** a glass card `confirm.cardWidth` wide, `confirm.targetGap` below the target (above it near the bottom of the screen), kept `confirm.screenInset` from every edge. It never changes size or opacity.

## No logo yet

Flash has no logo. The app ships no icon artwork (no `.icns` and no `CFBundleIconFile`), and the menu bar item is a plain SF Symbol.

## Settings

The window works like System Settings:
- a sidebar with `NavigationSplitView`;
- grouped `Form`s;
- a native control for every value, with no custom rows.

| Section | Contents |
|---|---|
| General | Start key, launch at login, session timeout |
| Brains | Accounts and keys, default engine, fast and smart model, test connection |
| Voice | Speech to text, voice, speak answers, interrupting |
| Look | Answer with, cursor size, text size, notch animation |
| Control | Background or takeover, apps Flash must never touch |
| Permissions | Live status of each permission, with a button to fix it |
| Privacy | What gets sent, history on or off, clear history |
| About | Version, licenses, links |

## Onboarding

One window, four steps (see [behaviour › first launch](behaviour.md#first-launch)), using system glass, large SF Symbols and standard buttons. Permission rows check their status live and turn green without the user doing anything.

## Tokens

Phase 0 creates `Design/Tokens.swift` with the tokens below. Add new tokens here.

| Token | Use |
|---|---|
| `notch.earWidth` | Extra width on each side while listening |
| `notch.cardWidth`, `notch.cardMaxHeight` | Expanded card |
| `notch.cornerRadius` | Bottom corners of the notch shape |
| `notch.pillWidth`, `notch.pillHeight` | Floating pill where there is no notch |
| `notch.morphDuration` | Matched-geometry morph between states |
| `notch.contentFade`, `notch.contentDelay` | Content fade once the shape leads |
| `notch.levelBarWidth`, `notch.levelBarHeight` | Voice level bars |
| `notch.shimmerWidth`, `notch.shimmerHeight`, `notch.shimmerDuration` | Thinking shimmer |
| `cursor.size`, `cursor.labelGap` | Flash's cursor |
| `cursor.flightMin`, `cursor.flightMax` | Flight duration range |
| `marks.stroke`, `marks.lifetime` | Drawings |
| `cursor.flightDistance`, `cursor.flightBow`, `cursor.flightBowMax` | Flight time scaling and gentle curve |
| `cursor.fadeDuration` | Cross-fade used instead of flight under Reduce Motion |
| `cursor.outline`, `cursor.smallScale` … `cursor.largeScale` | Cursor outline and the Look › cursor size setting |
| `cursor.rippleSize`, `cursor.rippleStroke`, `cursor.rippleDuration` | Click ripple |
| `marks.sizeSmallScale` … `marks.sizeExtraLargeScale`, `marks.defaultSpan` | Mark style sizes and single-point span |
| `marks.cornerRadius`, `marks.arrowHeadLength`, `marks.arrowHeadAngle` | Boxes, highlights and arrowheads |
| `marks.highlightOpacity`, `marks.fadeDuration`, `marks.textWidth` | Highlight fill, mark fade and on-screen text width |
| `marks.increasedContrastScale` | Heavier strokes under Increase Contrast |
| `spacing.xs` … `spacing.xl` | Layout |
| `layout.cardRadius` | Glass card corners |
| `settings.windowMinWidth`, `settings.windowMinHeight`, `settings.sidebarMinWidth` … `settings.sidebarMaxWidth` | Settings window and sidebar |
| `onboarding.windowWidth`, `onboarding.windowHeight`, `onboarding.progressWidth` | First-launch window |
| `permissions.pollInterval` | Permission status refresh while visible |
| `brains.testTimeout`, `brains.modelListHeight` | Test connection limit and model list height |
| `notch.earRadius` | Concave fillet where the open notch meets the menu bar edge |
| `notch.closedCornerRadius`, `notch.restCornerRadius` | Bottom corners when closed and at rest |
| `notch.morphBounce`, `notch.contentFadeOut`, `notch.closeHold` | Spring bounce, content fade-out and how long the panel stays up while closing |
| `notch.levelResponse`, `notch.hideScale` | Voice level response and the pill's shrink as it hides |
| `confirm.cardWidth`, `confirm.targetGap`, `confirm.screenInset` | Confirmation card at its target |
| `cursor.systemScale` | Flash's cursor relative to the system arrow |
| `cursor.shadowRadius`, `cursor.shadowOffset`, `cursor.shadowOpacity` | Pointer shadow |
| `cursor.rippleFillOpacity` | Faint fill inside the click ripple |
| `marks.haloWidth`, `marks.haloOpacity` | Halo under mark strokes and text |

## Evidence for UI changes

A pull request that changes UI includes:
- captures in light and dark mode, at 2×;
- a short screen recording for anything that moves;
- confirmation that Reduce Motion and Increase Contrast were checked.
