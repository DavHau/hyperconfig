# Aircon widget: design spec

Bar item plus popup panel for `climate.aircon_living_room_aircon_living_room`
("Aircon", ESPHome Haier). Target setup: noctalia v5, top bar, 34 px thick, capsules on,
Tokyo-Night dark. Built only from the plugin `ui.*` controls.

Sizes are logical px. Spacing and radii use noctalia's own `Style::` constants
(lib/ui/style.h), so the widget reads like the control-center tabs:
spaceXs 4, spaceSm 8, spaceMd 12, spaceLg 16, panelPadding 14, radiusMd 6,
radiusLg 9, radiusXl 12 (card), controlHeightSm 32, controlHeight 38,
controlHeightLg 44, font sizes mini 11, caption 13, body 14, title 16, header 20,
animFast 100 ms, animNormal 200 ms. Use palette roles only, no hex values, so the
widget follows the theme.

## 0. State model (each state is one screenshot)

| id | condition | bar | panel |
|----|-----------|-----|-------|
| S1 cool    | state `cool`                                  | B-cool    | P-cool |
| S2 dry     | `dry`                                         | B-dry     | P-dry |
| S3 fan     | `fan_only`                                    | B-fan     | P-fan |
| S4 auto    | `auto`                                        | B-auto    | P-auto |
| S5 heat    | `heat`                                        | B-heat    | P-heat |
| S6 off     | `off`                                         | B-off     | P-off |
| S7 unavail | entity state `unavailable` (AC offline)       | B-unavail | P-unavail |
| S8 offline | HA unreachable / request failed / no token    | B-offline | P-offline |
| S9 pending | local change sent or debouncing, not yet confirmed | B-pending | P-pending |
| S10 error  | a command failed and was rolled back (shown for 5 s) | B-error | P-error |
| S11 hint   | scrolled while off (shown for 1.5 s)          | B-hint    | (none) |
| S12 room   | `current_temperature` is not null             | (tooltip) | P-room |

Plus TT-cool: the bar tooltip in S1.
Mode colour (the `modeColor` role), used for the bar glyph, the panel header icon and the selected mode tile:
cool `primary`, dry `tertiary`, fan_only `on_surface`, auto `secondary`, heat `error`.
In this widget, `error` red means "heat" or "a command failed", and a failure always
comes with the `alert-triangle` glyph. Offline and unavailable are not errors. They
always render grey (`on_surface_variant`).

Mode glyphs: cool `snowflake`, dry `droplet`, fan_only `propeller`, auto `brightness-auto`,
heat `sun`, off `air-conditioning-disabled`, generic `air-conditioning`.
All of these exist in the bundled tabler.json. `fan` does not exist.

## 1. Bar item

Tree: `ui.row{gap=4, align="center"}` holding [glyph 16, label]. On a vertical bar it is a
column and the label drops the degree sign.

| state | glyph (color) | label (color) |
|-------|---------------|---------------|
| cool..heat | mode glyph (`modeColor`) | `24°` (inherit bar fg) |
| off        | `air-conditioning-disabled` (`on_surface_variant`) | none |
| unavail    | `plug-connected-x` (`on_surface_variant`) | none |
| offline    | `cloud-off` (`on_surface_variant/0.6`) | none |
| pending    | mode glyph (`modeColor`) | new value, `modeColor`, bold |
| error      | `alert-triangle` (`error`) | last confirmed value (bar fg) |
| hint       | `air-conditioning-disabled` | `off`, `on_surface_variant`, 1.5 s |

- Width stability: the label sits in a `ui.row{minWidth=26, justify="center"}` (a label's own
  `width` only caps it; 26 px is `30°` measured at the bar font). Every value from 16 to 30 is
  two digits plus a degree sign, so the capsule never changes width while you scroll. The width
  changes only between "has label" and "glyph only", and that is a real state change.
- No ring or progress bar in the bar. The capsule has room for about 20 px across, and the
  number already carries the information.
- Hidden (`setVisible(false)`) only if the plugin isn't configured (no URL or token). Otherwise it is always
  visible, offline included, so the user can see why the AC isn't controllable.
- Tooltip, as `setTooltip` rows (key / value):
  - on: `Aircon` / `Cooling`; `Target` / `24 °C`; `Room` / `27.5 °C` (only if present);
    `Fan` / `Auto`; `Swing` / `Off`; `Preset` / `None`; then a hint row with an empty key:
    `Scroll: target · Right-click: turn off`
  - off: `Aircon` / `Off`; `Target` / `24 °C`; hint `Click to open`
  - unavail: `Aircon` / `Unavailable`; hint `The AC is not responding (power or Wi-Fi?)`
  - offline: `Aircon` / `Home Assistant unreachable`
  - pending: `Aircon` / `Setting 23 °C…`

## 2. Bar interactions

- Left click: `noctalia.togglePanel(<id>:panel)`. This is the only way to turn the AC on
  from the bar.
- Scroll, vertical axis only, any `steps`: up (negative steps) raises the target by 1 per
  step, down lowers it. Clamp to 16..30; at a limit, don't send anything or flash.
  - Debounce: the shown value changes right away (state pending). The service call
    (`climate.set_temperature`) fires 700 ms after the last step, then waits for HA to
    confirm. A burst of 5 notches sends one call.
  - Confirmation means the entity's `temperature` equals the sent value, checked by polling
    or by the HA response. No confirmation within 8 s means rollback and state error for 5 s.
  - Scroll while off, unavailable or offline does nothing to the device. Off shows hint S11
    for 1.5 s. Unavailable and offline don't react at all; the tooltip already explains why.
    Scrolling must never power the AC on.
  - Horizontal scroll is ignored.
- Right click: turn off only, and only when the AC is on (`climate.turn_off`, applied
  optimistically). When the AC is off, unavailable or offline, right click does the same as
  left click (opens the panel). Turning the AC off by accident costs little. Turning it on
  by accident costs power while nobody is home, so turning on always goes through the panel.
- Middle click: left to noctalia (opens the widget settings). Don't bind it.

## 3. Popup panel

Manifest: `width = 340`, `height = "content"`, `max_height = 520`,
`placement = "attached"`, `position = "auto"`, `open_near_click = true`,
`keyboard_focus = "on_demand"`. It opens under the bar item like the control-center
popovers.

Root: `ui.column{gap=12, padding=14}`. Sections top to bottom:

### 3.1 Header row
`ui.row{gap=12, align="center"}`:
- Icon chip: `ui.box`-like column 36x36, radius 9, fill `modeColor/0.15`, centred glyph 20 in
  `modeColor`. Off: glyph `air-conditioning-disabled`, fill `surface_container_high`, glyph
  `on_surface_variant`. Unavailable/offline: `plug-connected-x` / `cloud-off`, same grey.
- Text column (gap 2, flexGrow 1): title `Aircon` 16 bold `on_surface`. Status line 13
  `on_surface_variant`: `Cooling · Fan auto`, `Off`, `Unavailable`,
  `Home Assistant unreachable`. When pending, a `loader-2` glyph 13 sits before the status text,
  rotating (see Motion), and the text reads `Updating…`.
- Power button: `ui.button{glyph="power", controlSize="md", width=38}`. On:
  `variant="primary"`, tooltip `Turn off`. Off: `variant="outline"`, tooltip `Turn on`. Turning on calls
  `climate.turn_on`, which restores the last mode. Disabled (`enabled=false`) when unavailable or offline.

### 3.2 Banner (unavailable / offline / error only, otherwise absent)
`ui.row{gap=8, padding=8, paddingH=12, radius=6, fill="surface_container_high"}`: glyph 16 and
13 px text with `maxLines=2`.
- unavailable: `plug-connected-x`, `on_surface_variant`: `The aircon isn't responding. Check its power or Wi-Fi.`
- offline: `cloud-off`, `on_surface_variant`: `Can't reach Home Assistant. Showing the last known state.`
- error: fill `error/0.12`, glyph `alert-triangle` `error`, text `on_surface`:
  `Couldn't change the temperature. Reverted to 24 °C.` (name the action that failed). Auto-hides after 5 s.

### 3.3 Temperature hero (card)
Card: `ui.column{fill="surface_container", radius=12, padding=14, gap=8}`.
- Row `align="center", justify="space_between"`:
  - `ui.button{glyph="minus", controlSize="lg", width=44, variant="outline"}`
  - Centre: row (gap 2, baseline-aligned visually): number `24`, 44 px bold `on_surface`,
    plus `°C`, 20 px `on_surface_variant`. Give the number a fixed `width = 56` and centre it,
    for the same no-jitter reason as the bar.
  - `ui.button{glyph="plus", controlSize="lg", width=44, variant="outline"}`
- Below: `ui.progress{height=4, radius=2, progress=(t-16)/14, fill=modeColor,
  track="outline_variant"}`. It shows where the setpoint sits in the range. No ring: a ring
  can't hold a centred number without overlay hacks, and the +/- layout matches noctalia's volume rows.
- Caption row 11 px `on_surface_variant`: `16°` on the left, `30°` on the right.
- Room temp (S12 only): caption 13 `on_surface_variant` under the number, `Room 27.5 °C`.
  When `current_temperature` is null, render nothing: no placeholder and no dash.
- Off: the number shows the stored target in `on_surface_variant`, and the progress fill
  becomes `on_surface_variant/0.4`. +/- are disabled. Changing the target must never turn the
  unit on (the ESPHome Haier unit may do so on a setpoint write), and disabled buttons make
  that explicit.
- At 16 the minus button is disabled; at 30 the plus button is disabled.

### 3.4 Mode tiles
Section label `Mode`, 13 `on_surface_variant`, 4 px above the row. Row of 5 equal tiles
(`flexGrow=1`, gap 6), in this order: Cool, Dry, Fan, Auto, Heat. Heat goes last because it's
rarely used. Each tile is a clickable `ui.column{height=56, radius=9, gap=4, align="center",
justify="center", onClick, tooltip}` holding glyph 18 and an 11 px label (`Cool`, `Dry`,
`Fan`, `Auto`, `Heat`).
- Selected (current mode, AC on): fill `modeColor/0.18`, border `modeColor` 1 px, glyph and
  label in `modeColor`, label bold.
- Unselected: fill `surface_container`, glyph `on_surface_variant`, label `on_surface_variant`.
- Off: no tile is selected and all tiles stay enabled. Clicking a tile turns the AC on in
  that mode (`set_hvac_mode`). That is an explicit choice, so it's fine.
- Unavailable/offline: whole row `opacity=0.55` (Style::disabledAlpha), no onClick.
"Off" is not a tile. Power is the header button only.

### 3.5-3.7 Fan, Swing, Preset (one card)
Card: `fill=surface_container, radius=12, padding=12, gap=12`.
- Fan and Preset: a column (gap 4) with the label above (13, `on_surface_variant`) and a row
  (gap 6) of equal chips (`flexGrow=1`, height 32, radius 6, fill `surface_container_high`,
  label 13 `on_surface_variant`): `Auto`, `Low`, `Med`, `High` / `None`, `Boost`, `Comfort`,
  `Sleep`. Selected chip = the mode-tile style: fill `modeColor/0.18`, 1 px `modeColor`
  border, bold `modeColor` label. (Chips instead of `ui.button` segments: the buttons'
  padding truncated "Comfort" at this width.)
- Swing: row of height 32 with the label `Swing` (13, `on_surface_variant`, no glyph) and a
  `ui.toggle` at the right (`vertical` <-> `off`).
- Off: controls disabled, card `opacity=0.55`, the values stay visible.
- Unavailable/offline: the same, showing the last known state; the mode row keeps the last
  mode selected in `on_surface_variant` (border + bold), like the chips.
- Dry and fan_only modes: keep the fan row enabled; Haier ignores what it doesn't support.

### 3.8 Pending and rollback (panel)
Every control is optimistic: it shows the new value immediately. The `loader-2` glyph in the
header status shows while any command is in flight. Temperature uses the same 700 ms debounce
as the bar. Other controls send immediately. Confirm timeout is 8 s, then roll back to the
last confirmed state and show the error banner (3.2) for 5 s. Keep the panel open: never
close it on an error.

### 3.9 Keyboard (`capture_keys`)
`["Up", "Down", "plus", "minus", "KP_Add", "KP_Subtract", "1", "2", "3", "4", "5", "p"]`
- Up / plus / KP_Add: +1. Down / minus / KP_Subtract: -1. Same debounce, ignored when off.
- 1..5: select mode Cool, Dry, Fan, Auto, Heat in tile order. This also turns the unit on.
  The panel is open and focused, so it's deliberate.
- p: power toggle.
- Esc: closes (host-owned). Tab moves focus through the controls (host-owned).
- No Left/Right bindings. Arrow-stepping through modes would send a command on every step.

### 3.10 Motion (subtle, panel only; the bar has no frame tick)
- Target number: on change, slide 6 px in the direction of the change (`translateY` from ±6
  to 0) and fade in (`opacity` 0.4 to 1), 100 ms ease-out, driven by `onFrameTick`. Turn
  `setNeedsFrameTick` off once the animation settles.
- Spinner: `loader-2` `rotation`, 360° per 900 ms, linear, only while pending.
- Nothing else animates: no pulsing tiles and no colour tweens. Panel open and close belong
  to the host.

## 4. Copy and formatting
- Product name is always `Aircon` (the HA friendly name), not "AC" or "Climate".
- Mode names: Cool, Dry, Fan, Auto, Heat; status verbs: Cooling, Drying, Fan only,
  Auto, Heating, Off.
- Temperatures: integers for the target (`24 °C`, a non-breaking space before °C). The bar
  shows `24°`. Room temperature has one decimal (`27.5 °C`). Never show "null", "NaN" or "--".
- Sentence case everywhere. Use the ellipsis character `…` for in-progress text, and no
  exclamation marks.
- Fan `medium` displays as `Med`. Preset `none` displays as `None`. All HA values map
  through a table, and an unknown value shows title-cased raw text.

## 5. Accessibility and contrast
- On Tokyo-Night the text roles are `on_surface` #c0caf5 and `on_surface_variant` #9aa5ce on
  `surface` #1a1b26 / `surface_container` #24283b. Both pass 4.5:1. Don't put body text in
  `outline_variant`, and don't use alpha below 0.55 on text.
- Colour is never the only signal: the selected tile also has a border and a bold label, and
  states have distinct glyphs (snowflake, droplet, plug-x, cloud-off, alert).
- Every glyph-only button and tile has a tooltip (`Decrease`, `Increase`, `Turn on`, `Turn off`, mode names).
- Hit targets: at least 32 px (sm). The +/- buttons are 44 px.

## 6. Don'ts
- Don't auto-size the number label, in the bar or the panel. Jitter is a bug.
- Don't turn the AC on from scroll, right click, or any bar gesture.
- Don't show a "current temperature" slot, a dash, or `0 °C` when the sensor is absent.
- Don't paint offline or unavailable in `error` red. Those states are grey; red is for heat
  and failures.
- Don't port HA's arc dial or dropdown "features". Use segmented buttons, which cost one
  click instead of two.
- Don't use hex colours, non-Tabler glyph names, or new sizes outside the Style scale above.
- Don't close the panel automatically after an action.
