# Canvas view: plan

Status: built 2026-12-03 (phases 0–4 and saved areas). The README describes what it does; this is the reasoning.

Different from the plan:
- The look follows the reference: breadcrumb top left, tools top right, views, Settings and options top centre.
- Windows snap to a 20-point grid and zoom rests on 5 % steps, so text lands on whole pixels at any zoom.
- No preview cache: a picture is never larger than its window on screen, so together they can't outgrow the screen.
- Video keeps playing during gestures.
- Added 2026-12-04: web page windows, notes, several boards, multi-selection; a chat box in every agent window instead of one docked; a board with all panes and one per project that fill themselves (⌘K moves between them); a blank background by default (the engraving is gone).
- Not tested on a 2x display: both screens here run at 1x.

Measured (release build, 28 windows, 1500×900): about +60 MB with plain terminals, up to +100 MB with six live and chat boxes; all 28 printing: 4 % CPU
zoomed out, 25 % at 60 % zoom with six live. No canvas object survives leaving the view.

A fourth view (⌃⌘4) next to Workspaces, Agents and Office: an endless board you pan and zoom, with a background
image or video, where panes are free-floating windows. Visual reference: the "Deska" screenshot (dark rounded
windows with a two-line header, floating pill bars, bottom dock, minimap and zoom control, full-bleed background).

## 1. What you get

```
┌──────────────────────────────────────────────────────────────────────────┐
│ ●●●        ┌ views │ project ▾ ⎇ branch │ + │ 🔍 │ ◆1 │ usage │ ⚙ ⋯ ┐   │  project bar, top centre
│                                                                          │
│ ┌──┐   ┌ Terminal 1 ● running ─┐ ┌ Fix copy ◆ needs you ─┐ ┌ Term 2 ──┐  │
│ │▣ │   │ Claude · shop · feat/x│ │ Codex · shop · fix/y  │ │          │  │
│ │▢ │   │ > …                   │ │ wants to run: …       │ │          │  │
│ │▢ │   │                       │ │ [Decline] [Approve]   │ │          │  │
│ │+ │   └───────────────────────┘ └───────────────────────┘ └──────────┘  │
│ └──┘ saved areas                                                         │
│          [+ Add pane] [Claude][Codex][Term]  [🎙 Assistant] [Inbox 1]     │
│                                                   [minimap] [− 100% +] ⛶ │
└──────────────────────────────────────────────────────────────────────────┘
```

| Feature | Behaviour |
|---|---|
| Pan | Two-finger scroll on the background, space + drag, or middle drag |
| Zoom | Pinch or ⌘ + scroll anywhere, 10 %–200 %, centred on the pointer; snaps at 100 % |
| Fly to | Double-click a window: it animates to 100 %. ⌘0: fit everything. Esc from a flown-to window: go back |
| Windows | Drag by the header, resize from edges, snap to neighbours with a fixed gap, bring to front on click, no limit on count |
| Add | Existing panes (picker, searchable) or new Claude / Codex / Cursor / Terminal for a project |
| Close | ✕ takes the window off the board; the pane keeps running. "Close pane" (ends it) is in ⋯, and asks if it is working |
| Needs you | Amber border and an Approve / Decline strip, at any zoom where the header is readable |
| Saved areas | Left dock: name the current camera position; click to fly there |
| Tidy | Arranges all windows, or the selection, in a grid grouped by project |
| Project bar | Top centre. Setting: always visible, or auto-hide (⌘B, or push the pointer to the top edge). ⇧⌘B hides all overlays |
| Chat box | One docked composer for the focused window (not one per window) |
| Sidebar and right rail | Hidden in this view for full bleed; the right panel opens from the project bar |

The project bar holds: view switcher, focused project and branch, add pane, ⌘K search, needs-you count, usage
meters, updates, Settings, and a ⋯ menu (background, tidy, bar behaviour). It carries the view switcher because
the sidebar, where it lives today, is hidden here.

## 2. Memory and CPU: what was measured

Throwaway test against the bundled SwiftTerm (1.99.2) on this Mac (M1 Pro, 16 GB, 1x external display).

| Measurement | Result |
|---|---|
| One terminal (100×31, 500 lines of history), not on screen | 0.75 MB |
| 24 terminals shown scaled down in one window, Core Graphics | +17–26 MB |
| The same with SwiftTerm's Metal renderer | +320–360 MB, not released after removal. **Do not use Metal** |
| 24 terminals on screen, all printing 20 lines/s | 79 % CPU |
| 4 on screen, all printing | 16 % CPU |
| 0 on screen, all printing | 1 % CPU |
| Scaled terminal: window point → terminal point | Correct, so clicking and selecting should work |
| Scaled terminal: columns and rows after zoom | Unchanged, so zoom never resizes the pty or makes Claude redraw |
| Copy a screen / draw a 480×300 preview | 0.1–0.2 ms / 0.7 ms, 0.55 MB per preview |
| Running now: 8 claude/codex processes | 0.9 GB (about 117 MB each, some 350–400 MB) |
| Running now: 19 MCP helper processes | 1.0 GB |

Conclusions:

1. Terminal objects are cheap. Unlimited windows is fine.
2. CPU comes from terminals that are *on screen*. The canvas must limit how many are.
3. The big memory cost is the CLI processes and their MCP helpers. The canvas must never start a pane just
   because it is visible, and must not stop idle-sleep from working.

Not measured yet: sharpness and memory on a Retina display (both screens reported 1x), and zoom smoothness.

## 3. Design

### 3.1 Level of detail

Each window is in one of four states, chosen from its on-screen size:

| State | When | What exists | Cost |
|---|---|---|---|
| Culled | Outside the viewport (plus a margin) | Nothing but the model | ~0 |
| Chip | On screen narrower than ~220 pt | Flat layer: colour, title, status | negligible |
| Preview | Wider, but scale < 0.6 or over the live limit | Header + bitmap of the terminal's text, redrawn at most once a second and only after new output | ≤ 0.6 MB |
| Live | Scale ≥ 0.6, in view, within the limit (default 6; focused always counts) | The real terminal view, interactive | pixels on screen + CPU when printing |

- Hysteresis (for example live at ≥ 0.62, back to preview at < 0.55) so windows don't flip while zooming.
- Live slots go to the focused window first, then by visible area, then by recent use.
- Previews are rendered off the main thread into an LRU cache with a hard cap (48 MB), at the size they are shown.
- A sleeping or never-started pane shows its last preview, or its title, with "Asleep · click to wake".

### 3.2 Zooming

The canvas surface is AppKit (`NSView` + layers), not SwiftUI: `.scaleEffect` does not reliably transform hosted
AppKit views, and `Store` is one big `ObservableObject` that would redraw every window on any change.

- All windows live in one "world" view. A window keeps its logical size; only the world is scaled.
- During a gesture: only a layer transform (GPU, no terminal redraw, no state changes of level of detail).
- When the gesture ends: commit the scale to the view bounds so text re-renders sharp, align to device pixels,
  then recompute states, mounting at most one live terminal per frame.
- A terminal's pty size changes only when you resize its window.

**Fallback if phase 0 shows blurry text or broken selection on Retina:** terminals are live only at exactly 100 %
(double-click flies there); every other zoom shows previews. Everything else in this plan is unchanged.

### 3.3 Fitting into the app

- Windows reference existing panes by id. Nothing is duplicated: the same session shows in Workspaces and Canvas.
- A pane created on the canvas goes into the project's workspace, in the first space with room (a new space if
  all are full). Activity detection, Auto mode, idle-sleep, Slack, the assistant and quit confirmation keep
  working unchanged, and the 8-per-space limit stays.
- A pane closed anywhere disappears from the canvas.
- A terminal has one host at a time (the existing `modeActive` rule in `TerminalHostView`).
- A pane shown at different sizes in two views is resized when you switch, and the CLI redraws. This already
  happens with the Office floating window.
- Leaving the canvas releases everything: terminals detached, previews dropped, background image or player freed.
  Unlike the other three views it is not kept mounted. Camera and layout come from the model.

Changes to existing behaviour:

| Where | Change |
|---|---|
| `Store.visiblePaneIDs` | On the canvas, only **live** windows count as visible. Otherwise zooming out would stop every pane from ever sleeping, and agent sessions from being closed. The selected space no longer counts while the canvas is up |
| `PaneView`'s start-on-appear | Not used on the canvas. Waking is a click |
| `focusOverride` | Set to the focused window, so Files, browser pointing and the assistant follow it |
| `SpaceView` mouse and ⇧⏎ monitors | Ignore events when the view is inactive; move ⇧⏎ to a shared place so it works on the canvas |
| Menu commands | On the canvas: ⌘T/Y/I/U add a window, ⇧⌘W takes it off, ⌘0 fits all, ⌘+ / ⌘− zoom, ⌘1–8 fly to window |
| ⌘K | On the canvas, flies to the project's windows instead of switching view |
| Usage meters | Follow the live windows |

### 3.4 Background

| Kind | How | Memory control |
|---|---|---|
| Colour / gradient | A layer; default, follows the theme | ~0 |
| Image | Decoded with ImageIO at the screen's pixel size, never at the file's | ~8 MB at 1080p, ~31 MB full Retina |
| Video | `AVPlayerLayer` + looper, muted, hardware decoded; capped at screen resolution | estimated 30–80 MB |
| GIF / animation | Converted once to HEVC on import, then treated as video | same as video; never all frames in memory |

The background stays fixed while you pan and zoom. Video pauses when the window is covered or minimised, the app
is in the background (setting), during gestures, in Low Power Mode and with Reduce Motion. A dim slider keeps
windows readable. Files are copied to `~/.projectn/backgrounds/`.

Window and bar backgrounds are near-opaque flat fills. Live blur over a video would cost GPU on every frame.

### 3.5 Persistence

New file `~/.projectn/canvas.json`, saved with a delay, decoded tolerantly. It is separate from `state.json` so an
older build cannot drop it.

```
Canvas   { id, name, camera {x, y, scale}, windows[], areas[], background, barMode }
Window   { paneID, frame, z }
Area     { id, name, camera }
```

The file holds a list of canvases, so more boards can be added later without a migration.

## 4. Code layout

New, in `Sources/ProjectN/Canvas/`:

| File | Contents |
|---|---|
| `CanvasModel.swift` | Codable types, camera maths, snapping, tidy, level-of-detail policy. No UI, fully testable |
| `CanvasStore.swift` | Load/save, add/remove, drop closed panes |
| `CanvasSurfaceView.swift` | AppKit surface: camera, gestures, culling, state changes |
| `CanvasWindowView.swift` | Window chrome, preview layer, live terminal host, needs-you strip |
| `CanvasPreviews.swift` | Off-main preview rendering and the capped cache |
| `CanvasBackground.swift` | Image and video, pause rules, GIF conversion |
| `CanvasHUD.swift` | SwiftUI: project bar, areas dock, bottom dock, minimap, zoom control, composer |
| `CanvasView.swift` | Wrapper that creates and destroys the surface with the view |

Edited: `App.swift` (mode, layer, commands), `SidebarView.swift` (fourth switch button), `Store.swift`
(visibility, add pane from canvas), `SpaceView.swift` (monitors), `ProjectSwitcher.swift`, `Usage.swift`,
`SettingsView.swift`, `README.md`.

## 5. Phases

Each phase ends in a build you can use.

| # | Delivers | Done when |
|---|---|---|
| 0 | Prototype of zooming with live terminals, on the Retina display | Text sharp at 60–200 %, selection and clicks accurate, gesture at 60 fps with 6 live. Otherwise take the fallback in 3.2 |
| 1 | View, pan/zoom, windows (preview + live), move/resize/focus, add/remove, persistence, sleep integration | You can work a day on it; tests pass |
| 2 | Limits and caches enforced, tidy, snapping, minimap, fit/fly | Budgets below met with 30 windows |
| 3 | The reference look: window chrome, project bar + hotkey, docks, needs-you strip, composer, branch in header | Matches the reference |
| 4 | Backgrounds: colour, image, video, GIF | Video budget met; paused when covered |
| 5 | Saved areas; then, if wanted: browser windows, notes, change count, several boards | |

## 6. Budgets and verification

Targets (extra footprint of the app process, not counting CLI processes):

| Scenario | Target |
|---|---|
| 30 windows, image background, 1080p | ≤ 120 MB |
| 30 windows, video background, full Retina | ≤ 200 MB |
| After leaving the view | within 20 MB of before |
| Idle canvas, nothing printing, no video | ~0 % CPU |
| 30 panes printing, zoomed out | < 10 % CPU |

- Unit tests: camera maths, hit areas, snapping, state policy and hysteresis, live limit, save/load, closed panes
  removed, visible-pane set (so idle-sleep still fires).
- Measured on a build with `footprint` and `sample`, with 5, 15 and 30 windows.
- A debug overlay (hidden setting) showing live/preview/chip counts and cache size.

## 7. Risks

| Risk | Answer |
|---|---|
| Scaled terminals blurry or glitchy on Retina | Phase 0 first; fallback defined |
| Gestures over a terminal scroll it instead of the board | Scroll goes to a terminal only when its window is focused; ⌘ + scroll and pinch always zoom |
| Many awake CLIs use gigabytes | Canvas never auto-starts; idle-sleep keeps working; bar shows how many are running |
| Preview text differs slightly from the live terminal | Same font and theme colours; it is a preview |
| Uncommitted work already in `Store.swift`, `App.swift`, `ProjectSwitcher.swift` | Commit or finish it before phase 1 |

## 8. Decisions for you

| Question | Proposed |
|---|---|
| What is on the board at first? | Empty, with "Add pane" and "Add all running panes" |
| One board, or one per workspace? | One board with saved areas; more boards later |
| Embedded browser windows in the first version? | No (phase 5); each web view can cost a few hundred MB |
