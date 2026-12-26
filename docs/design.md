# Design

Flash should feel like Apple made it. When in doubt, do what macOS does.

## Rules

1. **System controls only.** Use AppKit and SwiftUI controls for buttons, toggles, pickers, text fields, forms, sidebars and menus. Don't draw your own control.
2. **System materials only.** Use Liquid Glass (`glassEffect`) and the system materials for surfaces. Don't make your own blur, gradient, shadow or border. The exceptions are the notch shape, which is solid black so it joins the hardware notch (see [D6](decisions.md#d6-the-notch-is-home)), and Flash's cursor and its label, which are near-black with a white border and a soft shadow so they read on any background, as a pointer must.
3. **System type and symbols.** SF Pro through text styles (`.body`, `.headline`…), never fixed point sizes. Icons are SF Symbols.
4. **System colours.** The accent colour and semantic colours (`.primary`, `.secondary`, `.red`…). Never a hex value. User style requests pick from system colours only.
5. **Tokens, not numbers.** Every size, spacing, radius and duration comes from `Design/Tokens.swift`. A new token is documented on this page in the same pull request.
6. **Standard motion.** SwiftUI springs (`Spring(duration:bounce:)`, `.smooth`) with token durations and bounces. With Reduce Motion on, spring and fly animations become cross-fades.
7. **Accessibility settings win.** Increase Contrast, Reduce Transparency, Reduce Motion, larger text and VoiceOver all work everywhere, and no style request can override them.
8. **Original.** Don't copy another product's shapes, cursor, colours, sounds or wording. See [CONTRIBUTING](../CONTRIBUTING.md#originality).

## The notch

The notch is a borderless, non-activating panel at status-bar level. It sits on every Space and over full-screen apps, and screen captures can't see it.

It behaves like a live system surface: one black shape that always grows out of the hardware notch and returns into it, sized by what it has to show.

| Mode | When | Shape and content |
|---|---|---|
| Closed | `idle` | Exactly the hardware notch, measured at run time, so nothing shows. The pill hides. |
| Compact | `listening`, `thinking`, `acting` or `speaking` with no text to show | Widens sideways by `notch.sideWidth` on each side, at the notch's own height, like a live status. A state indicator sits on the left shoulder; the level bars (listening, speaking) or a progress indicator (thinking, working) sit on the right. |
| Expanded | Your words while you speak, the request, steps, an answer, or a question | Drops below the notch into a card `notch.cardWidth` wide whose height is measured from its content, up to `notch.cardMaxHeight`. The band beside the notch keeps the indicator and bars in the same place; once steps show, the running step carries the activity instead of the band. On the pill, the band spans the card so the indicator lines up with the text. |

It drops below the notch only when there is text to show. The rule is a pure function (`NotchSurfacePlan`) and is tested.

**Card content.** The request is the card's title (`.headline`, white). Below it, one section cross-fades in place: nothing more while you speak or Flash thinks, the steps while it works, the answer (`.body`) while it speaks, or the question with Deny (Esc) and Allow (⌘↩). Steps show a live activity indicator (`progress.indicator` with the system's variable-colour effect) while they run, then resolve calmly to a check in secondary text; only a failure uses colour. The palette is pure black with white and secondary text. Text uses system text styles only.

**Hierarchy.** The route (which brain is answering) is no longer shown: it's a setting, not part of the task, and it competed with the request. Stop stays as one small icon-only bordered button (`stop.fill`, circle) next to the title. Esc Esc stops from the keyboard, but the pointer and VoiceOver need a visible way to stop, so it earns its place.

**Confirmations.** A question appears at the target, next to Flash's cursor; the notch card asks only when there's no target or it's off screen. It's always full size.

- **Geometry comes from the screen.** The notch's width and height are read from `NSScreen.auxiliaryTopLeftArea`, `auxiliaryTopRightArea` and `safeAreaInsets`. They are never hardcoded per Mac model.
- **Shape:** the top edge joins the screen edge. Each top corner is a concave shoulder that leaves the menu bar edge tangentially and turns straight down into the body. Every radius is a function of the shape's size relative to the closed notch: the shoulder grows by `notch.shoulderGrowth` per point the shape widens on each side, up to `notch.shoulderRadiusMax`, and the continuous bottom corners grow from `notch.closedCornerRadius` by `notch.cornerGrowth` per point the shape drops, up to `notch.cornerRadiusMax`. Closed, the shoulder is 0, so the shape is exactly the hardware notch. Because the radii come from the size, size and corners always animate together.
- **No notch:** on Macs without one, and on external displays, the same shape floats at the top centre, below the menu bar, as a glass pill: a capsule at rest whose corners grow toward `notch.cornerRadiusMax` as it opens.
- **Motion:**
  - Opening (to a larger mode) uses `Spring(duration: notch.morphDuration, bounce: notch.morphBounce)`, which overshoots by about 2%. Closing (to a smaller mode) uses a critically damped `Spring(duration: notch.closeDuration, bounce: 0)`. Size changes inside the open card, such as a new step or a streaming answer, use `notch.resizeDuration` with no bounce.
  - The size is measured from the content in the same layout pass as the state change, so the change and its size animate in one spring. Fixed boxes are never used.
  - Content enters with blur (`notch.contentBlur`), scale from the top edge (`notch.contentScale`) and opacity, starting `notch.contentDelay` after the shape starts and lasting `notch.contentFade`. It leaves over `notch.contentFadeOut`, well before the shape closes.
  - State changes inside the open card cross-fade in place over `notch.crossFade`; the title stays put, so nothing jumps.
  - The panel stays up for `notch.closeHold` after idle so the close finishes. Its first frame is the closed notch, so even the first open grows out of the hardware.
  - Captures of the open, morph and close motion are sampled from the same springs (`NotchMotion`) by `flash-app-test --render`.
- **Liveliness:** an open card that takes the pointer (steps, answer, question) swells by `notch.hoverGrow` on each side while hovered and eases back to `notch.pressGrow` while pressed. Listening and thinking stay click-through so the menu bar beside the notch keeps working.
- **Level bars:** `notch.levelBarCount` capsules on the right shoulder show a rolling history of the measured level (`NotchPresenting.voiceLevel`, yours while listening and Flash's own while it speaks). Every publish pushes one sample, so bar `i` is the level `i` publishes ago, newest next to the notch, eased over `notch.levelResponse`. There is no randomness or idle animation: with no audio (nil) or silence (0) the bars are flat dots and still. The mapping is a pure, tested function (`LevelHistory`).
- **Accessibility:** with Reduce Motion, modes cross-fade in place, nothing springs or grows, the symbol effects stop, and the level bars update without easing. With Increase Contrast, secondary text becomes primary and the pill gets a separator-colour hairline. With Reduce Transparency, the pill is the opaque window background.

## Flash's cursor

- **Look:** its own pointer, a compact, softly rounded triangular arrowhead. A straight left edge and a 45° leading edge meet at a sharp tip; the base is cut in a shallow chevron, mirrored across the arrow's axis, so it reads as an arrow without a tail. The foot, wing and chevron corners are circular fillets. The fill is near-black (pure black lifted by `cursor.fillLift`) in light and dark mode. A crisp white border `cursor.border` wide is drawn outside the fill, so it reads on dark content, and a soft shadow lifts it off light content. Increase Contrast thickens the border and uses pure black.
- **Hotspot:** the tip of the fill is the hotspot. Drawing the pointer at a target puts the tip exactly on the target point.
- **Size:** the system arrow's height as AppKit reports it (`NSCursor.arrow`), times `cursor.systemScale` so it's slightly smaller than yours, times the Look › cursor size setting. If AppKit reports no size, `cursor.size` is used. The SDK doesn't expose the accessibility pointer size setting.
- **Label:** a small capsule next to it says what's about to happen ("Click Send", "Typing…"). It matches the pointer: near-black with a white hairline (`cursor.labelHairline`), white `.callout` text and the same shadow. It's measured, centred on the pointer's body, flips to the left near the right edge, and always stays inside the display's visible frame, clear of the menu bar, notch and Dock.
- **Flight:** a gentle curve to the target, taking 250–400 ms depending on distance. It always arrives before the action.
- **Click:** a near-black ring inside a white border, over a faint dark fill, spreads out from the click point and fades.
- **Idle:** it rests beside your pointer and follows it loosely.
- **Overlay:** one see-through, click-through window per display, which screen captures can't see.

## Drawing and on-screen text

- **Marks:** arrow, circle, box, highlight and text. Their stroke widths and sizes are tokens, and their colours are system colours. Arrows have a filled head. Strokes and text sit on a soft halo in the window background colour (`marks.haloWidth`, `marks.haloOpacity`) so they read on busy content.
- **Lifetime:** marks fade after `marks.lifetime` unless they're pinned.
- **Restyling:** "bigger", "smaller", "make it red", "move that left" or "pin that" edit marks and on-screen cards in place. Relative moves use `marks.moveStep`; "that" is the item under the pointer, else the newest item.
- **Answers near the cursor:** a glass card with text-style sizes `s`, `m`, `l` or `xl`. It's measured and placed below and to the right of its anchor, moving left or above when there's no room, and always stays inside the visible frame.
- **Confirmations at the target:** a glass card `confirm.cardWidth` wide, `confirm.targetGap` below the target (above it near the bottom of the screen), kept `confirm.screenInset` from every edge. It never changes size or opacity.

## No logo

Flash has no logo and no decorative glyph anywhere. The app ships no icon artwork (no `.icns` and no `CFBundleIconFile`). Text headers (About, the welcome step, the notch card) use no glyph at all. The menu bar item is the word "Flash" in the system menu bar font: it stays visible and clickable, VoiceOver reads it, and it adds no mark.

## Settings

The window works like System Settings:
- a sidebar with `NavigationSplitView`;
- grouped `Form`s;
- a native control for every value, with no custom rows.

| Section | Contents |
|---|---|
| General | Start key, launch at login, session timeout |
| Brains | Accounts and keys, default engine, fast and smart model, test connection |
| Voice | Speech to text (on-device or cloud), voice (system or provider), provider keys, speak answers, interrupting, live screen frames |
| Look | Answer with, cursor size, text size, notch animation |
| Control | Background or takeover, apps Flash must never touch |
| Permissions | Live status of each permission, with a button to fix it |
| Privacy | What gets sent, history on or off, clear history |
| About | Version, check for updates, licenses, links |

## Onboarding

One window, four steps (see [behaviour › first launch](behaviour.md#first-launch)), using system glass, functional SF Symbols and standard buttons. Permission rows check their status live and turn green without the user doing anything.

## Tokens

Phase 0 creates `Design/Tokens.swift` with the tokens below. Add new tokens here.

| Token | Use |
|---|---|
| `notch.sideWidth` | Width the compact state adds on each side of the hardware notch |
| `notch.cardWidth`, `notch.cardMaxHeight` | Expanded card |
| `notch.cornerRadiusMax`, `notch.cornerGrowth` | Largest bottom corner, and how fast corners grow as the shape drops |
| `notch.shoulderRadiusMax`, `notch.shoulderGrowth` | Largest concave shoulder, and how fast it grows as the shape widens |
| `notch.pillWidth`, `notch.pillHeight` | Floating pill where there is no notch |
| `notch.morphDuration`, `notch.morphBounce` | Opening spring and its slight overshoot |
| `notch.closeDuration`, `notch.resizeDuration` | Critically damped closing spring, and size changes inside the card |
| `notch.contentFade`, `notch.contentDelay` | Content reveal once the shape leads |
| `notch.contentBlur`, `notch.contentScale`, `notch.crossFade` | Content enters and leaves with blur and scale; states cross-fade inside the card |
| `notch.levelBarCount`, `notch.levelBarWidth`, `notch.levelBarSpacing`, `notch.levelBarHeight` | Level bars: one per sample of history |
| `notch.hoverGrow`, `notch.pressGrow` | The open card's growth while hovered and pressed |
| `cursor.size`, `cursor.labelGap` | Flash's cursor |
| `cursor.flightMin`, `cursor.flightMax` | Flight duration range |
| `marks.stroke`, `marks.lifetime` | Drawings |
| `cursor.flightDistance`, `cursor.flightBow`, `cursor.flightBowMax` | Flight time scaling and gentle curve |
| `cursor.fadeDuration` | Cross-fade used instead of flight under Reduce Motion |
| `cursor.outline`, `cursor.smallScale` … `cursor.largeScale` | Hairline on glass surfaces under Increase Contrast, and the Look › cursor size setting |
| `cursor.border`, `cursor.fillLift`, `cursor.labelHairline` | Pointer's white border outside its near-black fill, and the label's white hairline |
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
| `notch.closedCornerRadius` | Bottom corners when closed, where the corner growth starts |
| `notch.contentFadeOut`, `notch.closeHold` | Content fade-out and how long the panel stays up while closing |
| `notch.levelResponse`, `notch.hideScale` | Easing between level samples and the pill's shrink as it hides |
| `confirm.cardWidth`, `confirm.targetGap`, `confirm.screenInset` | Confirmation card at its target |
| `cursor.systemScale` | Flash's cursor relative to the system arrow |
| `cursor.shadowRadius`, `cursor.shadowOffset`, `cursor.shadowOpacity` | Pointer shadow |
| `cursor.rippleFillOpacity` | Faint dark fill inside the click ripple |
| `marks.haloWidth`, `marks.haloOpacity` | Halo under mark strokes and text |
| `marks.moveStep` | Distance a relative "move that left/right/up/down" shifts a mark or card |

## Evidence for UI changes

A pull request that changes UI includes:
- captures in light and dark mode, at 2×;
- a short screen recording for anything that moves;
- confirmation that Reduce Motion and Increase Contrast were checked.
