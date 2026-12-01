# Sessions and time: one model

**Status:** stories written and decided 2026-11-28; step 1 (a session's end) built the same day, step 2
(Time card into sessions, time in no session on Day) 2026-11-29. Follows
[sessions.md](sessions.md), [time-tracking.md](time-tracking.md), [away-time.md](away-time.md) and
[stale-tasks.md](stale-tasks.md). The full set of stories, with mocks, lives outside the repo; this
keeps the decisions and the story ids the code cites.

## The problem

A session is current by when the notes file was last written (90 minutes). Time is counted by project
focus and input (10 minutes). Old work ages by picks and keeps (21 days). Each was right on its own, and
together they disagree about what a session is: focused hours with nothing written leave no session, and
a one-line capture into an unfocused project starts one.

## The model

1. **A session is attention plus writing.** It begins when you focus a project or write to it, and stays
   current while either goes on.
2. **A session has an end, and the end is derived:** the last attention span or write inside it, worked
   out on read. Nothing new is stored.
3. **Time with no session is a question, not a loss.** An away and a focused span with no session are
   answered the same way: count it to a project, optionally as a session.
4. **Old work meets today through four verbs:** Pick Up, Keep, Drop, Skip.
5. **Two kinds of signal.** *Needs you* is act now (due work, notifications). *Tend* is look soon
   (stale trees, unanswered aways, projects due for review, waits gone quiet, cold projects with no next
   step). They never share a mark.

## Decisions

- **D1 — Attention decides the current session**, as well as writes.
- **D2 — When focus opens a session, its heading is written on the first write.** Until then Day draws it from its
  attention span, so no empty headings are made.
- **D3 — In a review, Pick Up is Next:** it keeps the tree and focuses it; the real pick happens in the
  session where the work is done.
- **D4 — Projects get a Not Now state, until a date.** It takes a project out of Tend and the review
  queue; its due work stays in Needs you.
- **D5 — "Session" is the word on screen.** "Sitting" in code and older docs means the same thing.
- **D6 — Standard UI language.** Every surface uses standard macOS controls and wording: menus, sheets,
  popovers, push buttons, disclosure rows.

## Stories the code cites

- **C2 — A session shows when it ended.** `SittingEntry.endedAt`: the latest task finished, dropped or
  picked up in it, moved later by the end of the last attention span it owns when the read asks for time
  (`withDurations`). `session.list` carries it (contract 1.26.0); `pm day` prints `9:10 AM – 10:45 AM`.

- **E6 — The Time card opens into sessions.** `TimeSpentItem.sessions`: a project's sessions in the
  period, oldest first, each with the spans it owns, then the spans in none (`session` nil). A project
  row's disclosure lists them; the spans stay one level down, for corrections.
- **E3 — Focused time with no session shows on Day.** `SittingList.unsessioned`, filled when a read asks
  for time. A single-day list draws each span of a minute or more as a quiet row, "Focused · 12m · no
  session", whose menu is Count as a Session in its project, Count for another, or Not Work. The Day
  card now always reads time, for this and for each session's end under its start time; durations are
  still drawn only with the setting on.
- **Which session a span belongs to** (`spanOwners`): the latest of its project that had begun by
  then, while it was still current, meaning its last sign of life (its start, a task finished, dropped or
  picked up, or a span it already owns) was no more than the 90-minute idle window before. Before
  this, any later span that day went to it, so a return hours later was counted to a session long cold.
  Session durations follow the same rule.
- **A2 / D1 — Attention keeps a session current** (`SessionAttention`, `sessionLastActive`): the idle
  window counts from the later of the notes file's last edit and the project's last attention span, at
  every write that picks a session (the contract's document writes, task add, a session note) and in the
  app's `willStartNewSession`.
- **D2 — Headed when you sat down:** a session a write starts is headed with the start of the run of
  attention it continues (spans no more than the idle window apart), that day, read from the log's last
  six hours and passed down as `SessionAttention.headingTime`. New Session is headed now.
- **A4 / H2 — A write no attention was on is a line, not a session** (`SittingEntry.kind`,
  `markingKinds`, contract 1.27.0). On a day the attention log recorded anything, a sitting that owns no
  span is `agent` when every journal write to it came from `mcp`, and `capture` otherwise. Day draws it
  as one line with a Capture or Agent tag and no end or duration; `pm day` adds `(capture)` or `(agent)`.
  Nothing is stored: the write still lands in the current session as before, and focusing the project
  afterwards makes it an ordinary one.
- **C1 — End Session…** (File menu, a standard alert sheet on the project window): a field, "Next time,
  start with…", and "Make it the focused task". It appends `next: <text>` as the session's last prose
  (`sessionNextLine`) and, when checked, adds the text as a task, which takes focus. Enabled only while a
  session is going. Sessions still end on their own.
- **D1 (stories) — Arriving in context:** once the project has gone cold, its card shows "Last session,
  Nov 16 · you left" over that line (`sessionLeftOff`): the last `next:` line of the newest session with
  anything in it. A later session without one means you moved on, and nothing is shown.
- **D5 on screen:** "Count as a Session", "One Session", and "Session" for an unnamed one replace
  "Sitting". Settings keys and `pmSitting` keep their names.

## Build order

1. ✓ A session's end (C2), in `session.list` and `pm day`.
2. ✓ The Time card opens into sessions; time with no session shows on Day (E6, E3).
3. ✓ Mark reviews by more than the label (F2): built in #25 as a line a finished review writes in its notes (`ProjectReview.wasReview`).
4. ✓ Attention keeps a session current, and a session a write starts is headed with when that attention began (A2, D1, D2). A1's focused time with no session already shows on Day (E3). Captures and agent writes are a line on Day (A4, H2).
5. ✓ End Session's next-step line, and arriving in context (C1, D1 of the stories).
6. One Tend list (G1, G3).
7. Write in Session and New Session, meetings, and the rest (A3, A5, B1, C3, E5).
