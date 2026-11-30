# Concepts

What each thing is, as built. Facts only; the design docs linked from each section hold the reasons.
Where a doc and the code disagree, this follows the code — see [Mismatches](#mismatches).

## Project and area

- Two kinds: `project` and `area`. The kind is read from the folder name, never stored. ([areas.md](areas.md))
- A project is named `{CODE}-{N} {Title}` (`W-1 Website Refresh`), lives in `active/`, and ends.
- A project number is unique across `active/` and `archive/`. Zero-padding follows the existing convention: `W-01` → `W-02`. ([README](../README.md#numbering))
- An area has a name and no number, lives in `areas/` (config `areasPath`), and doesn't end.
- Both archive into one `archive/`. Unarchiving returns each to its home root. The verb is Archive for a project, Put Down for an area.
- Project folders: `deliverables/`, `docs/`, `resources/`, `previews/`, `working files/`. Area folders: `docs/`, `resources/`.
- A folder is an area only if its notes file resolves. `pm adopt` writes a notes file into an existing folder and changes nothing else.
- Areas have the same notes, tasks, sessions, focus and capture as projects. There are no `area.*` actions; `project.create` takes `kind`.

## Notes file

- `docs/Notes - {Title}.md`. The title is the folder name without its `CODE-N ` prefix.
- Frontmatter keys: `pm-icon`, `pm-icon-recolor`, `pm-color`, `pm-texture` (+ `-reach`, `-strength`, `-pixel`, `-tile`), `pm-events`, `pm-part-of`, `pm-folders`.
- The first `# ` line is the title.
- Callouts, in order: `[!summary] Summary`, `[!question] Problem`, `[!info] Goals` (numbered, three slots), `[!info] Approach`. ([templates/notes.md](../templates/notes.md))
- An area has Summary and Goals. Problem and Approach are kept only if they already hold text.
- `## Links` — a mirror of the canvas's Links frame. See [Links](#links).
- `## Learnings` — a bullet list.
- `## Sessions` — `### ` session headings, newest first, each followed by prose and tasks.

## Session

Also called a *sitting* in the app. ([sessions.md](sessions.md), [tile-sessions.md](tile-sessions.md), [SessionWindow.swift](../pm-swift/Sources/PmLib/SessionWindow.swift))

- A heading under `## Sessions` and everything below it until the next heading.
- Two roles: a journal entry (when you sat down, what you were thinking) and the place tasks are written.
- Heading: `### EEE, MMM d, yyyy[ label]` — e.g. `### Thu, Sep 18, 2026 9:10 AM · Week in review`.
- Label: an optional start time (`h:mm AM/PM`, local), then an optional name after ` · `. A label that doesn't start with a time is all name.
- Every session PM starts is given its start time. Renaming keeps the time.
- Dates are local time.
- **The current session** — where every write without an explicit place goes (`task.add`, `session.note`, quick bar capture, CLI, Raycast, pick-up):
  1. No heading for today → start one.
  2. Today's newest session is empty → reuse it, whatever its age.
  3. Today's newest session is warm → join it.
  4. Today's newest session is cold → start one.
- Warm means the notes file was modified within the last 90 minutes. Edits made in Obsidian count. The window is fixed.
- Only today's heading is considered, so a session that crosses midnight becomes two.
- New Session joins the current session like any write. ⌥ New Session and `session.start` with `new: true` always start one, except that an empty session is reused.
- `pm notes session add` always adds a heading.
- A session's note is its whole body, prose and task lines together, in written order. `session.note` appends to the current session.
- Several sessions on one date are told apart by an ordinal: 0 is the topmost, i.e. newest.
- A session reference is `{date, ordinal, index, digest}`. The digest is of the label and ignores the time. It resolves as hit, relocated (same day) or stale. ([SessionRef.swift](../pm-swift/Sources/PmLib/SessionRef.swift))
- Sessions with nothing in them (blank lines only) are removed when a project is opened. A session holding only picks is kept. The file's modification time is restored, so the idle window isn't reset.
- Delete Session is offered only for a session with no tasks.
- `session.start` with `at` starts a session at a past time, placed among the others by time; untimed sessions count as their day's earliest.
- `session.backfillTimes` / `pm backfill-times [--write]` dates untimed sessions:
  - from the earliest journal, done-log or pick-log event that day, rounded down to 5 minutes;
  - 9:00 AM when there is no evidence;
  - always kept between the timed sessions either side.
- Untimed sessions are drawn under one "Earlier" mark on their day.
- What a session gathers besides its own lines: the older tasks picked up during it. See [Pick](#pick).

## Task

([task-identity.md](task-identity.md), [NotesTodos.swift](../pm-swift/Sources/PmLib/NotesTodos.swift))

- A line: `- [ ] text`. Written `<text> waiting: [[target]] due: <date> @`. Tokens in any order are read; an edit writes them in that order.
- States: `- [ ]` open, `- [x]` done, `- [-]` dropped. Done or dropped is *closed*.
- Subtasks are indented 2 spaces per level. A tree is a task and the run of deeper tasks after it; a tree never crosses a session heading.
- Due: `due: YYYY-MM-DD[ HH:mm]`. A bare date is noon local time. A task without a date takes the earliest date among its ancestors.
- Waiting: `waiting: [[target]]`. A task without a wait takes its nearest waiting ancestor's. See [Waiting](#waiting).
- A task reference is `{project, session, sessionOrdinal, line, digest}`:
  - `line` counts task lines in the session; prose doesn't count;
  - `digest` is the first 8 hex characters of SHA-256 of the text, without the due, waiting and focus tokens;
  - it resolves as hit, relocated (found exactly once elsewhere) or stale.
- Leftovers (`task.leftovers`): open tasks in sessions before a date, grouped by project then session, oldest first. Each session carries a lede: its name, else its first subheading, else its first paragraph.

## Pick

([sessions.md](sessions.md) D1–D5, [PickLog.swift](../pm-swift/Sources/PmLib/PickLog.swift))

- Picking up an older task records that you worked on it in the current session. The line stays where it was written.
- A pick covers a whole tree, named by its root.
- Picks go into the current session only. Picking up in a cold project starts a session; that heading is the only change to the notes file.
- Recorded in `.pm-picked.ndjson` in the project folder: append-only, never pruned.
  - `picked` — the task (`session`, `ordinal`, `line`, `digest`, `text`) and the session it went `into`;
  - `released` — `reverses` the pick it cancels;
  - `retargeted` — the task's new digest after its text changed;
  - `kept` — the task's tree was kept in a catch-up review: no `into`, cancelled by a `released` naming it. See [Stale](#stale).
- A pick whose task or session no longer resolves isn't drawn. It is never an error.
- Picks up: focusing an older task; Pick Up on the row menu; dragging a task onto the current session; ticking, editing, or setting a due date or wait on an older task; adding a child to an older tree.
- Doesn't pick up: focus advancing on its own; reopening; dropping.
- Drag onto another session picks up; ⌥-drag moves the line. Dropping into an older session without ⌥ isn't allowed.
- A session draws its prose, its own tasks, then **Picked up**, each with where it came from. The older session shows "picked up Sep 17" on the root.
- A pick is undone with the edit that made it, as one ⌘Z step.

## Drop

- Closing a task without doing it, written `- [-]`.
- `task.drop` drops open descendants too and advances focus. `task.reopen` reopens done or dropped.
- Progress counts a dropped task as resolved, not done. `pm done` leaves dropped tasks out unless given `--dropped`.

## Stale

([stale-tasks.md](stale-tasks.md), [TaskStaleness.swift](../pm-swift/Sources/PmLib/TaskStaleness.swift))

- A tree is stale when every open line in it is undated, not focused, and untouched for 21 days.
- Touched: the end of its sitting's day, its tree's latest pick (`picked`), or its latest keep (`kept`), whichever is latest.
- A project card's pile, the dock's card and the menubar fold stale trees under one line: "N older tasks, untouched for 3+ weeks". A find unfolds them.
- Catch Up (from that line, the menubar, or a Projects card row): one stale tree at a time, oldest first. Keep, Pick Up, Drop, Skip, Drop the Rest. Each is one ⌘Z step.
- `task.keep` writes `kept` and nothing else.

## Review

([project-review.md](project-review.md), [ProjectReview.swift](../pm-swift/Sources/PmLib/ProjectReview.swift))

- A sitting named `Review` (or beginning with it), with something in it, or one whose note has the closing `Reviewed: …` line (so a rename keeps it a review). The newest is when the project was last reviewed; nothing else is stored.
- Review Project… starts one and walks: Since Last Time, The Brief, Older Tasks (Catch Up), Dates and Waits, Your Thoughts, Wrap Up. Empty steps are left out.
- The thoughts become the sitting's note, followed by `Reviewed: <what it did>.` A review that did nothing removes its empty heading.
- `ProjectHealth` reads why a project is creaky: stale trees, overdue, waits released, focus gone quiet, no sitting for three weeks, and (not a creak on its own) an empty brief.

## Done log

([done-report.md](done-report.md))

- `.pm-done.ndjson` in the project folder, with its baseline in `.pm-seen.json`.
- Events: `completed`, `reopened`, `dropped`. Never pruned.
- Written by comparing the notes with the baseline after each notes write and before each report. It isn't written by the actions themselves, so edits made in Obsidian are counted too.
- `task.done` / `pm done [today|week] [--since] [--until] [--dropped]`, archive included, newest first.

## Focus

([task-focus-flow.md](task-focus-flow.md))

- The focused project: `~/.config/pm/focused.json`, one for every surface.
- The focused task: a trailing ` @` on one line of a project's notes. One per project.
- Completing the focused task moves focus within its session to the first open of:
  1. its parent's first leaf;
  2. its next sibling's first leaf;
  3. its parent.
  Failing those, it goes to the first open leaf anywhere; failing that, it clears.
- Focus moving on its own skips waiting tasks. Focusing a task yourself doesn't.
- `task.diveIn` focuses the first open leaf under the focused task. A new task takes focus.
- `project.focus` also starts timing that project. See [Time](#time).
- No focused project is a state of its own ([spaces.md](spaces.md)). Unfocus Project: the menu bar item's menu, a dock mark's right-click menu, the quick bar's `>`, the Project menu. `focused.json` is written with no key.
- Unfocusing ends the attention span with why `unfocused`; nothing is timed until a project is focused again.
- Anything that focuses a project ends it: a project window or satellite becoming key, Switch Project, the CLI.
- Capture with nothing focused and a line typed: "Add to <project>" for up to 4 recent projects (end of the current session), then Go to a project…
- The dock rings the focused project's mark in its colour; the icon is drawn smaller inside the ring.

## Windows

- Restore (Settings, on by default): every window open at quit comes back — project windows, windows on a canvas file, windows on no project — each at its frame and screen, in its place in the stack, minimized or in full screen if it was (UserDefaults `PMWindowOpenWindows`; read from `PMWindowOpenProjects` and `PMWindowOpenFrames` once).
- A full-screen window is remembered at the frame it comes back to.
- Tabs come back per project (`ProjectTabMemory`), not per window: two windows on one project reopen alike.

## Waiting

([links.md](links.md) — about waiting, not project links)

- Stored once, on the task: `waiting: [[target]]`. What a project is waited on for is found by scanning.
- A target is matched, case-insensitively, by folder name, title, `CODE-N`, then unambiguous prefix. Roots are searched active, then areas, then archive.
- Outcomes: `pending` (target live), `released` (target archived), `unresolved` (a person, or ambiguous).
- A target with a code resolves by the code and is drawn with the project's current title.
- The Waiting list: `task.waiting`, ⌃⌘W.

## Capture

- `capture.parse` reads due phrases (Today, Tomorrow, This Weekend, Next Week, In Two Weeks, `in 2w`, weekdays, a time) and a trailing `@project`.
- Quick bar modes: capture (no prefix), find task `/`, go to project `@`, command `>`, session note (⌃⌥N).
- Capture placements: under the focused task, after it (⌥ before), end of session, session note.
- No inbox: capture goes to the focused project's current session.

## Canvas

([canvas-workspaces.md](canvas-workspaces.md), [items.md](items.md), [ProjectCanvas.swift](../pm-swift/Sources/PmLib/ProjectCanvas.swift))

- One per project or area: `<project>/docs/<Title>.canvas`, made on first use. If that file isn't there, a lone canvas in `docs/` is used, then a lone canvas at the project root.
- Obsidian JSON Canvas. Node kinds: `text`, `file`, `link` (a web card), `group` (a frame). Plus edges.
- Keys PM adds are prefixed `pm`, and keys PM doesn't know are kept as they are.
- A new canvas holds the project card: a file card on the project's notes.
- Items: text, file (folders included), view and page cards. Frames are sections, not items.
- Doc cards: a card you write in is a markdown file in the board's `docs/`, shown by a file card. ([CanvasDocCards.swift](../pm-swift/Sources/PmLib/CanvasDocCards.swift))
  - Made by: drawing a card, pasting or dropping text, `card.add`, Convert to Document.
  - A new card's file is `Untitled.md`, marked `pmUntitled`. It is renamed after its first line on step-out, once.
  - A card left empty is removed with its file.
  - A text card from before doc cards stays in the canvas until it's written in. Stepping out after writing makes it a doc card; ⌘Z takes it back to text and leaves the file.
  - Deleting a doc card offers to move its file to the Trash when no other card on the board shows it.
  - Board search matches what doc cards say.
  - The sidebar's filter (⌥⌘F) matches the same, and is the way to find a card: the board is no longer a sidebar row, only Go ▸ Canvas (2026-11-28; [spaces.md](spaces.md) § Filtering the sidebar).
  - Text cards remain for view cards (`pmView`) and when `docs/` can't be written.
- Lenses (List, Grid, ⌥⌘1–3), picking on the board (⌥B), the peek, the crossing's pose and Tidy Up were removed 2026-11-29. The sidebar and its filter are the list now.
- View cards: a text card with `pmView` — `day`, `waiting`, `search`, `leftovers`, `coming-up`, `projects`, `time` — plus `pmProjects`, `pmPeriod`, `pmQuery`, `pmLayout`. What a view shows is never written to the file. ([views.md](views.md))
- Project card presets (`pmShows`): everything, current, tasks, brief, sitting.
- Inbox frame: marked `pmRole: "inbox"`. Cards added without a place go here (`card.add`, Services).
- Links frame: marked `pmRole: "links"`. See [Links](#links).
- Contract: `card.list`, `card.add`.

## Workspace

([canvas-workspaces.md](canvas-workspaces.md))

- A layout never turns into the board under you (2026-11-29): no ⌥B or Pick Cards on Canvas, ⌘− means the card or nothing, ⌘W past the last tile closes the tab or window, and every crossing between a layout and the board is a cut. Since PR 2 there is no way to the board at all: Go ▸ Canvas, Canvas in New Window, Open Canvas File… and the Board row are gone, every project window has the sidebar frame (`PMProjectFrameOff` is retired), a project with nothing up shows its notes, and a space with nothing up shows Nothing Open.

"Workspace" in code and in these docs; **Layout** on screen. See § Menu words.

- A named set of tiles in columns. A column is a stack of tiles; a tile holds one card, or several as tabs.
- ⌘Return tiles the selection into a workspace named automatically ("Workspace", "Workspace 2"). The same cards reopen the same workspace.
- The canvas is a permanent tab of its own; each workspace is a tab.
- Stored on this Mac (UserDefaults `PMCanvasWorkspaces`, by canvas path), never in the `.canvas`.
- Tabs in a tile: ⌥[ and ⌥]; dragged along the strip or off it.
- Maximize fills the window with one tile or card. It isn't saved.
- A satellite is a tile moved out into a window of its own; a tile of tabs becomes a window of tabs. Its content is lent to the window, not reloaded.
- Move to New Window: a tile's menu, a tab's menu, a tile dragged out past the window's edge, and (2026-11-13) any one card on the free canvas, not only web cards. A tile let go over one of the board's satellites joins it as tabs.
- A satellite opened with no frame of its own cascades from the last one up; with none up, it is centred. A remembered frame whose title bar is on no screen comes back on the screen it overlaps most, else the main one, shrunk to fit (`CanvasSatelliteWindow.onScreen`).
- Satellites off the free canvas are remembered and restored as tiled ones are (scope `""`); before 2026-11-13 they were remembered and never restored.
- A tile out keeps its slot in the tiling, shown as an Empty: the card's icon and name, "In a window", Show, Bring Back. Bring Back and closing the window put the card back into that slot. The name and icon follow the card while it is out: a page that navigates renames its slot.
- Satellites stay out while another workspace is up, while their window shows another project, and after their window closes: the board they came from is kept, off screen, until their last one comes home or a window shows that workspace again, which takes them over where they are (`CanvasSatelliteKeeper`). They are put away when their workspace's tab goes, or on quit, and brought back with it (UserDefaults `PMCanvasSatellites`).
- The last tile out — by Pop Out or by hand — puts the workspace's window away. Not for a workspace of one tile. Remembered (UserDefaults `PMCanvasPoppedOut`): a relaunch that brings the satellites back keeps the window away. Showing the window forgets it.
- Closing a satellite, or its workspace's window, changes nothing else on screen: no window comes back or forward, and the board's selection and tabs stay. A popped-out window stays away after the last satellite closes; the dock brings it back. Bring Back raises the window and picks out the card's tile.
- ⌘Z or ⇧⌘Z whose step would take away a card that is out in a satellite (closing its window) waits for a second press, as ⌘R does: "Press ⌘Z again to Undo …". Read from the step before it runs (`CanvasUndoStep`, `PageFirstMenu.undoClosesWindows`).
- Quit and relaunch bring back every satellite — those whose workspace is in a window, and those out with no window — at its windowed frame, minimized or in full screen if it was (`CanvasSatellites.Record`). A satellite of a workspace in a background tab comes back when that tab is shown. With no window: a window that is never shown brings them out and closes (`CanvasSatelliteKeeper.restoreKept`, UserDefaults `PMCanvasKeptWorkspaces`).
- A satellite becoming key makes its board's project the focused project, as a project window becoming main does. A canvas that is no project's board changes nothing.
- Satellite header: the title bar's own height (28 pt, no toolbar). The title clears only the controls showing. The card's name, then the workspace's. Bring Back (↙) and Gather show while the pointer is over the window, title bar included.
- With a page showing: Back, Forward, Reload. Back and Forward list their history when held (0.4 s) or right-clicked. Reload is Stop while the page loads.
- In a satellite, the Page menu (⌘[ ⌘] ⌘R ⌥⌘R ⌘L ⇧⌘R, Mute, Print, Export as PDF, More Page Commands), ⌘F and ⌘+ ⌘− ⌘0 act on the card showing (`CanvasSatelliteWindow`'s page commands). Before 2026-11-13 they were dim: they are the board's, and the board is not in a satellite's responder chain.
- ⌘L in a satellite: the address typed over the header's words; Return goes there (an address, else a search on Settings' engine), Escape or leaving the field puts the words back. Open Page as New Card there makes a tab in the satellite.
- ⌘F in a satellite with a page showing: a find field at the header's trailing end, WebKit's find. Return next, ⇧Return previous, Escape closes. A note's editor answers ⌘F itself.
- ⌘W in a satellite of several tabs closes the tab showing: its card goes back to its slot, quietly, as closing the window does for every tab. With one tab, ⌘W is the window. The close button and ⇧⌘W are always the window.
- Satellite tabs: the icon becomes × under the pointer. Dragged along the row, a tab reorders; dragged off it (24 pt above or below, or out of the window) and let go: over another satellite of the board, it joins that one; over the board's window, it comes back; elsewhere, a window of its own there, this one's size. Right-click: Bring Back to the workspace, Move to New Window, Close Tab, Close Other Tabs.
- A link in a list that reorders, inside a satellite, drags along its list as on the board: the row lit, a line where it goes. Let go along the list, it moves and is not followed.
- A satellite of a space's board is named for the space (window title, the mark's tooltip). It becoming key makes that space the one used last.
- Move Tiles to Windows (was Pop Out Workspace): every tile into its own satellite, opened over its tile; the workspace's window is put away. A verb on the workspace, never a tile: the header's button (any workspace, a single tile included), a workspace chip's menu, and the menu bar's workspace items.
- Gather Windows (was Gather Workspace): every satellite of the workspace home, and its window back. With every tile out, the tiling is rebuilt from where the windows are: columns left to right, tiles top to bottom. With some out, each fills its slot. The rearranging is one undo step.
- Satellite dock: a floating panel while any project window is open or any satellite is out, whichever app is in front, on every Space. At the screen's leading edge until dragged — by a mark or the glass between — then where it was left (UserDefaults `PMSatelliteDockPlace`: screen, inset, middle as a fraction of the screen's height). Re-placed when displays change, always inside the visible frame. Its corners are concentric with its icons'. Liquid Glass, as the Mac's Dock. One mark per open project — each project window, and any project with windows out and no window of its own — drawn as an app icon: a squircle in the project's colour with its icon (or the workspace's initial) in white. No count badge. The flyout is glass tinted toward the project. Hover opens a flyout to the right: for a project, its card, 320 × 553 (11:19) whatever it holds — the companion's header (New Task, New Session, Show Window), then the card set to Current with the focused task pinned first, the latest session's last 3 note lines, the line to add to its note, and 5 still-open tasks before "N more"; no origin chips (`CanvasDockCard`). The card scrolls; a row per workspace with windows out sits at its foot: its name, a button per window, Gather. For a window on a file: its name, Show Window and the rows. The card takes the keyboard when it asks for it (a row picked, an editor or the note line opened); while it has it, the flyout stays up with the pointer away, and goes when the keyboard goes elsewhere. Escape gives the keyboard back, or closes the flyout. Clicking the mark shows the project's window — a popped-out workspace's window at that workspace; for a project with no window, one opened on it.
- Dock buttons draw their own tooltips (`CanvasDockTip`): the panel never activates Folio, and AppKit shows tooltips only in the active app.
- Focus hint: hovering a window's button in the flyout rings that window on screen in the project's colour, concentric with its corners, until the pointer leaves (`CanvasFocusHint`). A window under others (wholly covered, or 40% or more) also comes up at 85% opacity and goes back to its place in the stack when the pointer leaves; clicking keeps it up (`CanvasWindowGhost`). Used nowhere else.
- The flyout opens on the side of the dock with room for it.

## Web card

([web-cards.md](web-cards.md))

- A `link` node. The file holds its saved address; browsing changes its live address. Only Set as Home (and pinning, under a frame) writes the live address back as the saved one. Go Home returns to the saved address. Under a frame only a pinned card has a home ([spaces.md](spaces.md) § Pinned cards have a home).
- The live address is remembered across relaunch, without the page's state.
- Session: `pmSession` names a profile; none means the shared one. "Private" is a single session shared by all private cards and never kept on disk.
- A scroll gesture belongs to what it began on: a card that has something to scroll, else the board, to the end of its momentum. A new swipe at the same pointer within 0.8s of a pan keeps panning, though the pan has carried a card under it (`CanvasBoardView.panCarriesFor`, 2026-11-05); moving the pointer or pausing aims afresh, so a swipe that starts on a card you went to scrolls that card.
- Zooming keeps the point under the pointer still (within a few pixels over a long zoom): every zoom (`setMagnification`, `magnification`, a pinch) grows the frame's room first and holds it still until the zoom settles, then trims it (`CanvasScrollView.growRoom`, `refitPanRoom`). Resizing mid-zoom moved the board under AppKit's arithmetic: content jumped or vanished while zooming (2026-11-05).
- A board pans in any direction, not locked to its main axis (`usesPredominantAxisScrolling` off, 2026-11-05).
- Panning and zooming a freeform board keep at least 120pt (on screen, at any zoom) of the cards in the window. The board's frame is the cards plus exactly that much travel a side (`CanvasPanBounds.room`), recomputed on zoom and window resize, so its edge is the limit and AppKit's elastic bounce and momentum work at all four edges (2026-11-05). Was: a fixed 1600pt margin with an inner limit in `constrainBoundsRect`, which wheel scrolls and zooms never ask — boards could be panned or zoomed off their cards, and the edges met first stopped dead without a bounce. Held as it was while tiled.
- Page budget: at most 8 live pages per board (1–24, `PMCanvasLivePages`). A page off screen stays live for 10 minutes (`PMCanvasOffScreenGrace`). Other pages are frozen and show a snapshot.

## Links

([ProjectLinksFrame.swift](../pm-swift/Sources/PmLib/ProjectLinksFrame.swift), [ProjectLinksSync.swift](../pm-mac/PM/Model/ProjectLinksSync.swift))

- A project's links are the web cards in its Links frame. A link's name is `pmLabel` on the card.
- A frame inside the Links frame is a group: several links under one label.
- Notes inside the frame are notes, not links.
- Order is the board's reading order.
- `## Links` in the notes is written from the frame, in its usual format: `- Name: url`, `- url`, or `- Name` with indented `- url` lines.
- Changes to `## Links` made by hand are carried to the frame: a line added makes a card; a line removed removes its card; a renamed or reordered line renames or moves its card.
- Changes on the board are written to `## Links`.
- The frame stores the list last written (`pmLinksMirror`), which is how each side's changes are told apart.
- Rows that aren't links stay in the notes and off the board.
- The app syncs after every read of a project's notes, and whenever a board's Links frame changes.
- `notes.addLink` syncs too, so a link added from `pm`, MCP or Raycast is a card with or without the app running.
- A project with links and no canvas is given one.

## Services

- Services ▸ Send to Focused Project in Folio, and Send to Project in Folio… (which asks, through the quick bar's project list).
- Files are moved into the project's `resources/` (a taken name gets a number) and added to the Inbox frame as file cards.
- Web addresses become project links.
- Other text goes into the current session's note.

## Views and calendars

([views.md](views.md))

- Seven kinds: Day, Waiting, Search, Leftovers, Coming up, Projects, Time.
- `session.list` / `pm day [today|yesterday|week|DATE]`: sessions in a range with their tasks by role — written, picked, finished, dropped — and work done elsewhere.
- A session can be dragged out of a view into a card of its own (`pmShows: "sitting"`).
- `pm-events` in frontmatter lists `{calendar, account?, match[]}`. A match is a case-insensitive "contains" on the event title; no match means the whole calendar.
- Events are read from Calendar, in the app, when shown. They are never stored.
- Set with Show Events From….
- Not built: events drawn in views; a session named after its meeting.

## Time

([time-tracking.md](time-tracking.md), [away-time.md](away-time.md))

- `~/.config/pm/attention.ndjson`: one log for every project, append-only.
  - `began`, and `ended` with a reason (switched, paused, locked, slept, resumed, elsewhere);
  - `counted` and `withdrawn`, for away time answered by hand.
- Durations are worked out when read, never stored.
- 10 minutes without input ends a span, back-dated to the last input. A span inferred without evidence is capped at 1 hour.
- Spans are measured, estimated or counted. A span belongs to the day it began and is split at midnight.
- A gap of 15 minutes or less, opened by a pause and ended on the same project, counts as work.
- Away time: gaps of 10 minutes to 4 hours are asked about — the newest in the menubar, all of them in the Time card. Answered with Count for… or Not Work (`time.count`).
- Apps marked not work (`PMNotWorkApps`) end a span after 60 seconds in front; so do sites marked not work (`PMNotWorkSites`), as the browser's front tab.
- In Folio, another project's link (a page in its `## Links`, or a Slack channel it links) in front for 5 minutes puts "Switch to …?" in the titlebar chip, and marks the span on the Time card. A Slack channel no project links, seen 5 minutes on two days, is offered for linking.
- Aways carry agent evidence: the minutes Claude Code transcripts (`~/.claude/projects`) were busy, per folder. Read on demand, never stored.
- A folder belongs to a project by `pm-folders` in its frontmatter, else by a folder name spelling its title. Counting an away for a project claims the busy folders nobody has.
- In Folio, aways also carry calendar evidence: timed events of projects with `pm-events`. A meeting is the suggestion ahead of an agent.
- An away whose agent evidence names only the project it interrupted, with no other project's meeting, is counted to it as estimated, without asking.
- `time.count` with `sitting` also writes a session at the away's start; `session.list` marks it `counted`.
- Aways show in: the menubar (dot, newest, N More Today), the project window's titlebar chip (Count and Switch), the Time card, and the Day card (hatched bands).
- `time.spent`, `time.aways`, `time.count`; `pm time [aways|count [--sitting]]`.

## Master project

([combining-projects.md](combining-projects.md))

- A member names its master in frontmatter: `pm-part-of: "[[S-004 Project Manager Tool]]"`. A master stores nothing; its members are found by scanning.
- One level: a master can't be a member, and a member can't be a master. Areas can be either.
- A master's card lists its members; the sidebar nests them; its progress and next due include theirs. Archiving a master offers to archive its members.
- `project.setPartOf`, `pm part-of`, Part Of…. Renaming a master rewrites its members' links.

## Journal and undo

([api-contract.md](api-contract.md))

- `~/.config/pm/journal.ndjson`: every write made through the contract (CLI, MCP, Raycast, app), with snapshots in `~/.config/pm/journal/`. Keeps 200 entries.
- Revision: the first 12 hex characters of SHA-256 of a file. Every read reports it.
- A write given a revision happens only if the file is still at it.
- `journal.undo` reverses the latest write only while the file is as that write left it; otherwise it reports a conflict.
- `dryRun: true` returns what a write would do, without writing.
- The app keeps its own ⌘Z stack, separate from the journal.

## Mismatches

- [task-identity.md](task-identity.md) says session dates are UTC; the code formats them in local time.
- [sessions.md](sessions.md)'s pick-log example has no `task.line`; the code writes one.
- [sessions.md](sessions.md) D3 puts Pick Up in the Task menu; as built, it's only on the row's menu.
- [links.md](links.md) lists parent/child projects as not built; master projects are built.
- Comments in `CanvasWorkspaces.swift` and `CanvasViewState.swift` still describe unnamed workspaces; [canvas-workspaces.md](canvas-workspaces.md) §7i names every workspace.
- [task-identity.md](task-identity.md) cites `NotesRawEdit.swift:562` for `sessionAddPreservingFormat`; it is now at line 632.

## Menu words

(2026-11-27.) One word for each thing and each act, in every menu, tooltip and undo step. Code identifiers keep their old names (`workspace`, `pin`, `masterStack`, `removeMenuTile`).

| Word | Means | Retired |
|---|---|---|
| Layout | A named set of tiles (a workspace) | Workspace, on screen |
| Close (Tile, Tab, Tile and Its Tabs) | Out of the layout; the card stays | Remove from Layout, Remove Tile from Layout, Out of the Layout, Remove from "X" |
| Delete Card | The card is gone (⌘Z brings it back). Always last, after a line, never beside Close | |
| Move to New Window | A card, tile or tab into a satellite | Move to Window, Move Tab(s) to Window |
| Open in New Window | A second project window showing a layout | |
| Move Tiles to Windows / Gather Windows | Every tile out, and every one back | Pop Out Workspace, Gather Workspace |
| Put Back in "X" | One satellite back into its slot | Bring Back to Workspace |
| Pin | Keep a card in the sidebar, and give it a home | |
| Go Home / Set as Home | A web card back on its home; the page it's on made its home | Back to Card’s Address, Make This the Card’s Address, Pin (an address), Pin Address |
| Lock Width / Lock Height; Lock Left Column | Hold a tile's or column's size | Pin Width, Pin Tile Width, Pin Left Column |
| Make Main Tile; Main and Stack | The big tile, and the arrangement with one | Master |
| Browser Profile ▸ | A web card's cookie jar | Session ▸ (a session is a sitting on a project) |
| Add Card ▸, Open Beside, Replace With ▸ | An existing card into a layout, beside the one in front, or into a tile's place | Add Card from Canvas, Open in a Tile Beside |
| Show ▸ | A card kind's settings: a project card's halves, a folder's view, a view card's period, projects and layout | Shows, Show As, View As, Period ▸ and Projects ▸ |

Every right-click menu runs from the smallest scope to the largest, then the removals: the card's own commands, Cut/Copy/Duplicate/Size (canvas only), the tile's or tab's section, Share, Close, then Delete Card. A tile's menu has no submenu of tile options; the strip's menu is what goes in, where the tabs sit, and Close Tile. A divider's is Lock and Even Out. A layout's menu is the same on its tab chip and its sidebar row (`WorkspaceCommands`): Open in New Window, Move Tiles to Windows, Arrange ▸, Rename…, Duplicate…, Delete…. A web card's Autoplay, Mute and Keep Running are at the foot of Page ▸.
