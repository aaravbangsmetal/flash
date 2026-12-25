# Design

Flash should feel like Apple made it. When in doubt, do what macOS does.

## Rules

1. **System controls only.** Use AppKit and SwiftUI controls for buttons, toggles, pickers, text fields, forms, sidebars and menus. Don't draw your own control.
2. **System materials only.** Use Liquid Glass (`glassEffect`) and the system materials for surfaces. Don't make your own blur, gradient, shadow or border. The one exception is the notch shape, which is solid black so it joins the hardware notch (see [D6](decisions.md#d6-the-notch-is-home)).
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
| `idle` | Hidden |
| `listening` | Notch width + 2 × `notch.earWidth` on each side; voice level on the right; a small Flash glyph on the left |
| `thinking` | Same size; a shimmer travels along the lower edge |
| `acting` | Grows down into a card (`notch.cardWidth`): the request on top, then steps with live status, then the route and a Stop button |
| `speaking` | The card shows the answer as it streams |
| `confirm` | The card shows the question with Deny (Esc) and Allow (⌘↩). Always full size. |

- **Geometry comes from the screen.** The notch's width and height are read from `NSScreen.auxiliaryTopLeftArea`, `auxiliaryTopRightArea` and `safeAreaInsets`. They are never hardcoded per Mac model.
- **No notch:** on Macs without one, and on external displays, the same shape floats at the top centre, below the menu bar, as a glass pill.
- **Transitions:** a single `matchedGeometryEffect` morph between states with `.smooth`. Content fades in after the shape settles.

## Flash's cursor

- **Look:** its own pointer shape: a rounded arrow in the accent colour, with a thin contrasting outline so it shows up on any background. It's slightly smaller than the system pointer, so it's clearly not yours.
- **Label:** a small glass capsule next to it says what's about to happen ("Click Send", "Typing…").
- **Flight:** a gentle curve to the target, taking 250–400 ms depending on distance. It always arrives before the action.
- **Click:** an accent-coloured ring spreads out from the click point and fades.
- **Idle:** it rests beside your pointer and follows it loosely.
- **Overlay:** one see-through, click-through window per display, which screen captures can't see.

## Drawing and on-screen text

- **Marks:** arrow, circle, box, highlight and text. Their stroke widths and sizes are tokens, and their colours are system colours.
- **Lifetime:** marks fade after `marks.lifetime` unless they're pinned.
- **Restyling:** "bigger", "make it red" or "move that left" edit marks in place.
- **Answers near the cursor:** a glass card with text-style sizes `s`, `m`, `l` or `xl`.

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

## Evidence for UI changes

A pull request that changes UI includes:
- captures in light and dark mode, at 2×;
- a short screen recording for anything that moves;
- confirmation that Reduce Motion and Increase Contrast were checked.
