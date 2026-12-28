# Design System - Owl Cleaner

## Product Context

- **What this is:** A local macOS cleanup utility that finds disk usage, classifies cleanup safety, and lets the user delete only what they choose.
- **Who it is for:** Mac users with full disks, especially developers with large build caches, simulators, package stores, duplicate files, and stale artifacts.
- **Product type:** Native macOS utility with a data-dense dashboard, menu bar companion, and safety-critical destructive actions.
- **Memorable thing:** "It shows exactly what is eating your disk, and it never makes deletion feel casual."

## Aesthetic Direction

- **Direction:** Native Utility Glass.
- **Decoration level:** Intentional, not expressive.
- **Mood:** Calm, technical, trustworthy. The app should feel like a serious macOS tool, not a marketing dashboard or web admin panel.
- **Design posture:** Disk cleanup is high-trust software. The UI can look polished, but it must make risk, selection, and deletion states more obvious than the decoration.

## Native App Principles

- Use AppKit controls where they carry platform behavior: `NSWindow`, `NSSplitView`, `NSTableView`, `NSOutlineView`, `NSButton`, `NSProgressIndicator`, `NSAlert`, `NSVisualEffectView`.
- Do not recreate the web app literally. Translate its hierarchy into native patterns.
- The first screen must answer three questions without reading instructions:
  - How much can I reclaim?
  - What categories are taking space?
  - What action is safe right now?
- Destructive actions stay visually separated from scan/navigation actions.
- Safety labels are text plus color. Never rely on color alone.

## Layout

### Window

- Default size: `1240 x 860`.
- Minimum size: `880 x 620`.
- Main structure: fixed sidebar plus flexible workspace.
- Sidebar width: `292`.
- Main content max readable width: `1100`.
- Background: dark base with subtle native material surfaces. Avoid a flat black window.

### Required Screen Structure

```text
+----------------------------+----------------------------------------------+
| Sidebar                    | Main Workspace                               |
|                            |                                              |
| Brand                      | Header: page title + scan state + actions    |
| Disk / cleanable meter     | Progress row                                 |
| Category navigation        |                                              |
|                            | Overview: category rows/cards                |
| Reclaimed footer           | Detail: selected category items table        |
|                            | Inspector: why, regen, delete status         |
+----------------------------+----------------------------------------------+
```

### Overview Mode

Use category rows/cards, not a generic table as the first experience.

Each category row must include:

- Category title.
- Total size.
- Item count.
- Safety split bar: safe, caution, risky.
- One-line description or largest item hint.
- Chevron/detail affordance.

### Detail Mode

Use a dense native table after the user chooses a category.

Columns:

- selection checkbox
- name
- size
- safety
- status
- path

The row inspector below or to the right shows:

- why cleanable
- how it regenerates
- project/app context
- current delete error, if any

## Typography

Use San Francisco through AppKit system APIs. Do not bundle web fonts for the native app.

- Display metric: `.monospacedDigitSystemFont(ofSize: 34, weight: .bold)`
- Page title: `.systemFont(ofSize: 28, weight: .bold)`
- Section title: `.systemFont(ofSize: 17, weight: .semibold)`
- Body: `.systemFont(ofSize: 13, weight: .regular)`
- Label: `.systemFont(ofSize: 12, weight: .medium)`
- Caption: `.systemFont(ofSize: 11, weight: .regular)`
- Data: `.monospacedDigitSystemFont(ofSize: 12, weight: .regular)`

Rules:

- Use tabular numbers for byte sizes, percentages, and counts.
- Avoid oversized headings inside panels.
- Use truncation for long paths, never wrapping that changes row height unexpectedly.

## Color

### Dark Palette

- Page: `#07070A`
- Sidebar material overlay: `rgba(18,18,24,0.72)`
- Panel: `rgba(255,255,255,0.055)`
- Panel hover: `rgba(255,255,255,0.090)`
- Hairline: `rgba(255,255,255,0.100)`
- Hairline strong: `rgba(255,255,255,0.160)`
- Text primary: `#F7F6F4`
- Text secondary: `#AEACA6`
- Text tertiary: `#77756F`
- Accent: `#5B9DFF`

### Semantic Colors

- Safe: `#3FCF6E`
- Caution: `#E5B234`
- Risky: `#FF5F56`
- Serious/admin: `#FF9A4D`
- Info: `#5B9DFF`

### Category Colors

Category colors must not use green. Green only means safe.

- Blue: `#5B9DFF`
- Violet: `#B07CFF`
- Orange: `#FF9A4D`
- Cyan: `#4FD6D6`
- Pink: `#FF6FAE`
- Slate: `#95A0B5`
- Sand: `#E0A86B`
- Sky: `#7CC4FF`

## Spacing

Base unit: `4`.

- `2`: hairline gaps
- `4`: icon/text micro gaps
- `8`: tight control internals
- `12`: row padding
- `16`: panel padding
- `24`: section spacing
- `32`: page padding
- `48`: large page spacing

Density: compact but not cramped. This is a repeated-use utility, not a landing page.

## Radius

- Small: `6`
- Medium: `8`
- Large: `12`
- XL panel: `16`
- Full pill: `999`

Rules:

- Rows use `8`.
- Panels use `12` or `16`.
- Do not make every element equally rounded.
- Nested radius should be smaller than the containing surface.

## Components

### Sidebar

- Material: `NSVisualEffectView` using `.hudWindow` or `.sidebar`.
- Width: `292`.
- Contains brand, cleanable meter, category navigation, reclaimed footer.
- Category selection uses source-list behavior, but custom row drawing is preferred over default blue table rows.

### Disk Bar

`OwlDiskBar`: one full-width bar for the whole disk, not a ring.

- Headline above it: free space.
- Segments: everything else, safe to clean, review first, macOS can remove, free.
- A legend names every segment with its size; color is never the only signal.
- Clicking a segment or its legend entry opens the matching list.
- Non-zero segments keep a minimum width so small ones stay visible.

### Category Row

Preferred implementation: custom `NSView` row inside `NSStackView` or custom `NSTableCellView`.

Height: `68`.

Layout:

```text
[icon] Category title                    size
       item count / largest hint         safety split bar
```

States:

- Rest: panel background.
- Hover: panel hover.
- Selected: accent-tinted background plus left accent rail.
- Empty: dimmed text, no safety bar emphasis.

### Item Row

Height: `32` to `40`.

Use native table for performance with large item counts.

Rules:

- Checkboxes fixed width.
- Size column right aligned.
- Safety column text + color.
- Status column text + icon where useful.
- Path column truncates middle or tail.

### Buttons

Primary scan:

- Accent fill.
- White text.
- Label: `Start Scan` or `Rescan`.

Secondary:

- Material background.
- Hairline border.

Danger:

- Red only for permanent delete or risky confirmation.
- Trash is not red; it is a reversible cleanup action.

Disabled:

- Opacity around `0.45`.
- No hover/press effect.

### Confirmation Dialogs

Use `NSAlert` for destructive confirmation.

Required content:

- Count of items.
- Total size.
- Destination: Trash or permanent delete.
- Extra warning if risky items are included.
- Permanent delete button must use destructive wording.

## Motion

Approach: expressive but purposeful. Motion signals state changes; it never delays an action.

- Button press: spring dip to ~96% scale; hover lifts primary actions 1pt and brightens their glow.
- Hover on rows/cards: state repaints cross-fade (`140-240ms`); category cards lift 2pt with a tinted shadow.
- Screen change (overview, category, tool pane): content fades up from 12pt below; overview cards cascade (35ms stagger, capped at 0.5s).
- Disk bar: segments glide to their new widths.
- Background: four soft aurora fields drift on 23–37s loops, composited by Core Animation.
- Scan progress: continuous but subtle.
- Row insertion/update: no layout jump. Data refreshes never replay entrance animations; only a change of screen does.
- Clicks act on mouse-down; the press animation is visual only.
- Tool panes: sections cascade in on open, loaded list rows fade up in sequence (first 14 only), stat numbers count between readings, and bars glide to new values.
- Respect Reduce Motion: every helper in `OwlDesign.Motion` becomes an instant change, and looping animations are not started.

## Native Implementation Rules

- Create reusable AppKit primitives in `app/native_design.swift`.
- Native dashboard files should depend on design tokens, not hardcoded colors.
- Prefer custom `NSView` row components for overview cards.
- Keep `NSTableView` for large item lists.
- Avoid `WKWebView` in the packaged app.
- There is no web dashboard. `public/` is gone, the server serves no HTML, and
  every `/api` route requires the native token.

## Native Primitives

All in `app/native_design.swift`. Nothing in the dashboard draws a rounded
rect, picks a color, or animates on its own.

| Primitive | Role |
|-----------|------|
| `OwlPanel` | Rounded, hairline-bordered surface |
| `OwlButton` | `.primary` / `.secondary` / `.ghost` / `.danger`, with hover and press states |
| `OwlChip` | Safety and status pills: text *and* color |
| `OwlSegmentBar` | Safe / caution / risky split |
| `OwlDiskBar` | The whole disk as one clickable bar with a legend (`app/native_care.swift`) |
| `OwlProgressRow` | Determinate task progress plus live shimmer |
| `OwlHoverView` | Hover/selection plumbing for custom rows |
| `OwlFlippedView` | Top-down document view for scrollable lists |
| `OwlScroller` | Legacy scroller with the light slot suppressed |

## Migration Status

1. ✅ Sidebar category source list with per-category color, symbol and size.
2. ✅ Full-width disk bar on the home screen (`OwlDiskBar`), replacing the ring gauge.
3. ✅ Overview cards first, item table only after choosing a category.
4. ✅ Safety as text + color in the table, plus a per-category split bar.
5. ✅ Row inspector with why / regeneration / error.
6. ✅ Native Full Disk Access banner wired to `POST /api/settings/fda`.
7. ✅ Native Memory, Battery, Status, Performance, Uninstaller, History and
   Settings panes (`app/native_panes.swift`), reached from a TOOLS section in
   the sidebar and deep-linkable from the menu bar popover.
8. ✅ Search, minimum-size and review filters in a dedicated filter bar
   (`buildFilterBar`). Note the original wording — "safety filters" — predated
   the tier model: with `risky` gone from Cleanup only two values remain, so
   three chips collapsed to one switch, and the control that actually mattered
   (search) was not even named.
9. ✅ Tier model (`lib/policy.js`): `reclaim` (pre-selected), `cost` (listed,
   never pre-selected), `owned` (reported, never deletable).
10. ✅ Space report (`Big & Yours`, `OwlSpaceReportPane`) — a read-only sibling
    section under CLEANUP with no checkbox anywhere in the file.
11. ✅ Pre-selection by default, stream-safe (`applyAutoSelect`).
12. ⬜ Project / duplicate clusters as an `NSOutlineView`. Deferred: this
    document keeps `NSTableView` for large item lists. The interim is the
    `Project` sort key, which keeps a project's artifacts contiguous.

## Decisions

- **`risky` left the cleaning flow entirely** rather than hiding behind a
  toggle. Docker disks, VMs, device backups, Xcode archives and big personal
  media are not cleaning decisions, and for most the honest action is the tool
  that owns the data (`docker system prune -a`). They stay fully visible with
  size and path — only the checkbox goes.
- **The Clean Safe Items number is what pressing the button frees right now**, and it
  only ever grows. It previously summed *every* item, `risky` and `displayOnly`
  included, so it advertised iPhone backups as reclaimable. One definition now:
  the server's per-item `autoSelect` flag.
- **`tier` never changes at runtime.** Live signals (running app, staleness)
  feed `autoSelect`/`blockers`, because the SSE `items` protocol is a keyed
  merge with no "moved collection" event.
- **Auto-selection is not gated on age or size.** Measured against a real home
  directory, an idle gate left 17.5 GB reclaimable with 0.1 GB pre-selected.
  For a pure cache recency is not a risk signal; the live-app check is.
- **Select All is scoped to the filtered set**, with the count in its label.
  The web dashboard deliberately did the opposite, which was the surprise.
  Filters never deselect, and checked-but-hidden is stated twice.
- **No press-and-hold delete.** Not a macOS gesture and inaccessible; the
  `.critical` `NSAlert` carries the weight and now lists what is about to go.

## Tool Panes

Every non-cleanup screen is an `OwlPane`: a scrolling column of `OwlSection`
cards built from the same primitives as the cleanup screen.

- Live values (CPU, memory, disk, network, battery, charge) come from the
  server's existing two-second `status` broadcast. No pane polls on its own.
- Lists that are not in that broadcast (processes, installed apps, login items,
  launch agents, history, settings) load when the pane is first shown.
- Panes are built lazily: opening the app pays for the cleanup screen only.
- Destructive pane actions (uninstall) show what will be removed, with sizes,
  before asking for confirmation — same rule as cleanup deletion.

## Decisions Log

| Date | Decision | Rationale |
|------|----------|-----------|
| 2026-08-16 | Native Utility Glass direction | Preserves Owl Cleaner's existing dark glass identity while translating it into platform-native AppKit patterns. |
| 2026-08-16 | Green reserved only for safe cleanup | Prevents category color from conflicting with safety meaning. |
| 2026-08-16 | Category overview before item table | Users need to understand where disk space is going before choosing individual files. |
| 2026-08-17 | Full-height sidebar under a transparent titlebar | The material should read as one continuous surface; the dashboard reserves its own strip for the traffic lights. |
| 2026-08-17 | Dashboard forces `darkAqua` | Stock controls (table header, scrollers, checkboxes, `NSAlert`) then match the painted surfaces without restyling each one. |
| 2026-08-17 | SF Symbols instead of the web UI's emoji | Symbols inherit weight and tint, so a category's color is carried by its icon rather than a separate swatch. |
| 2026-08-17 | `NSTableView` for items, custom views for categories | 25 categories are a hand-drawn list; a category's item count is not, and the table keeps large groups scrolling smoothly. |
| 2026-08-17 | Selection/action bar hidden in overview mode | A row of permanently disabled destructive buttons trains users to ignore them. |
| 2026-08-17 | Category overview is a responsive card grid | One card per row wasted most of the window; the column count now follows the available width (~330pt per card, capped at three). |
| 2026-08-17 | Category order frozen during a scan | Ranking by size while sizes stream in makes rows leapfrog each other, so the list is unusable exactly when the user is watching it. Canonical order during the scan, size order once it settles. |
| 2026-08-17 | Scan progress reads "sizing…", not "0 B" | Names arrive before sizes; a real zero and an unmeasured item must not look the same. |
| 2026-08-17 | Sweep animations are tapered, not solid | A flat translucent arc or rectangle sliding across an empty track reads as a rendering glitch rather than progress. |
| 2026-09-27 | Custom confirmation sheet instead of NSAlert | NSAlert is 260pt wide and frame-lays its accessory view, so the delete list overflowed onto the warning text. `OwlConfirmSheet` shows size as the headline, each warning as its own tinted callout, and the item list with category chips. Esc cancels; Return confirms only reversible (Trash) actions — a permanent delete must be clicked. |
| 2026-09-27 | Panes: icons on every row, switches for settings | Rows show the app's own icon (or a coloured symbol chip for daemons and non-app entries), stat tiles carry a chip, empty lists get a centred placeholder, and Settings uses label + NSSwitch rows instead of checkboxes. |
| 2026-09-27 | Glass surfaces, brand gradient, and motion | Flat fills with uniform hairlines read as a dated admin panel. Surfaces now have a top-lit sheen and a gradient edge, primary actions use the accent → accentDeep gradient with a glow, and the idle states have a focal point. |
| 2026-08-17 | One scrolling source list for CLEANUP + TOOLS | At the 620pt minimum height a fixed tools block plus 25 categories does not fit. |
| 2026-12-28 | Disk bar replaces the ring; suggestions lead the home screen | The ring showed a total but not what to do next. A bar shows every part of the disk to scale and each part opens its own list. |
| 2026-12-28 | One definition of "safe" (`autoSelect`) for every bulk action | Select Safe used the wider `safety` field and ticked caches of open apps in rows the list then hid. |
