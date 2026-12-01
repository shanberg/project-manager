import XCTest
@testable import PmLib

/// The idle window: when a write joins the last sitting and when it starts a new one.
final class SessionWindowTests: XCTestCase {
    /// A project whose only session is today's, with a note and a task in it.
    private func fixture(today: Date) -> String {
        """
        # My Project

        ## Sessions

        ### \(formatSessionDate(today))

        Something I wrote this morning.

        - [ ] Todo one
        """
    }

    /// A file with a `## Sessions` heading and nothing under it.
    private static let empty = """
    # My Project

    ## Sessions
    """

    private let now = Date(timeIntervalSince1970: 1_756_000_000)   // Aug 2026, mid-afternoon UTC

    // MARK: The window itself

    func testColdOnlyPastTheWindow() {
        XCTAssertFalse(sessionHasGoneCold(lastEdited: now.addingTimeInterval(-60), now: now))
        XCTAssertFalse(sessionHasGoneCold(lastEdited: now.addingTimeInterval(-sessionIdleWindow + 1), now: now))
        XCTAssertTrue(sessionHasGoneCold(lastEdited: now.addingTimeInterval(-sessionIdleWindow - 1), now: now))
    }

    /// Not knowing when the file was last touched must never be read as "start a new session" — the
    /// document's shape is not something to guess at.
    func testUnknownLastEditIsNotCold() {
        XCTAssertFalse(sessionHasGoneCold(lastEdited: nil, now: now))
        XCTAssertEqual(sessionIdleWindow, 90 * 60, "The window is 90 minutes")
    }

    // MARK: Resolving the session to write into

    /// A warm project keeps writing into the session it already has.
    func testWarmProjectReusesItsSession() throws {
        let raw = fixture(today: now)
        let session = try XCTUnwrap(currentSessionPreservingFormat(
            rawText: raw, lastEdited: now.addingTimeInterval(-10 * 60), now: now))
        XCTAssertFalse(session.started)
        XCTAssertEqual(session.sessionIndex, 0)
        XCTAssertEqual(session.rawText, raw, "Nothing to write, so nothing changed")
    }

    /// Past the window, the same project gets a second session for the same day — above the first,
    /// and labelled with the time so the two headings can be told apart.
    func testColdProjectStartsASecondSessionToday() throws {
        let raw = fixture(today: now)
        let session = try XCTUnwrap(currentSessionPreservingFormat(
            rawText: raw, lastEdited: now.addingTimeInterval(-3 * 3600), now: now))
        XCTAssertTrue(session.started)
        XCTAssertEqual(session.sessionIndex, 0, "Sessions are newest-first, so the new one leads")

        let sessions = try parseNotes(markdown: session.rawText).sessions
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(sessions[0].date, sessions[1].date, "Both are today")
        XCTAssertEqual(sessions[0].label, sessionTimeLabel(now))
        XCTAssertFalse(sessions[0].label.isEmpty, "A same-day sibling needs telling apart")
        XCTAssertTrue(sessions[0].body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertTrue(sessions[1].body.contains("Todo one"), "The old session is untouched")
    }

    /// The day's first sitting says when it began too: a day read across projects is put in order by
    /// these times (docs/views.md D4).
    func testFirstSessionOfTheDayCarriesItsTime() throws {
        let session = try XCTUnwrap(currentSessionPreservingFormat(
            rawText: Self.empty, lastEdited: now.addingTimeInterval(-30 * 3600), now: now))
        XCTAssertTrue(session.started)
        let sessions = try parseNotes(markdown: session.rawText).sessions
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions[0].label, sessionTimeLabel(now))
        XCTAssertEqual(sessions[0].startTime, sessionTimeLabel(now))
    }

    /// A heading with nothing under it is a sitting that never started, so writing into it starts it —
    /// however long ago it was made. Otherwise the rule would stack empty headings on empty headings.
    func testAnEmptySessionIsReusedHoweverStale() throws {
        let raw = """
        # My Project

        ## Sessions

        ### \(formatSessionDate(now))
        """
        let session = try XCTUnwrap(currentSessionPreservingFormat(
            rawText: raw, lastEdited: now.addingTimeInterval(-8 * 3600), now: now))
        XCTAssertFalse(session.started)
        XCTAssertEqual(try parseNotes(markdown: session.rawText).sessions.count, 1)
    }

    /// A name `session.start` was given goes after the time rather than in place of it.
    func testAGivenNameFollowsTheTime() throws {
        let session = try XCTUnwrap(currentSessionPreservingFormat(
            rawText: fixture(today: now), lastEdited: now.addingTimeInterval(-3 * 3600), now: now,
            label: "Standup"))
        let started = try parseNotes(markdown: session.rawText).sessions[0]
        XCTAssertEqual(started.label, "\(sessionTimeLabel(now)) · Standup")
        XCTAssertEqual(started.startTime, sessionTimeLabel(now))
        XCTAssertEqual(started.name, "Standup")
    }

    // MARK: The time and the name

    /// Every heading anyone has written still parses, and means what it meant.
    func testALabelIsATimeANameBothOrNeither() {
        let cases: [(String, String?, String)] = [
            ("", nil, ""),
            ("9:10 AM", "9:10 AM", ""),
            ("9:10 AM · Week in review", "9:10 AM", "Week in review"),
            ("Week in review", nil, "Week in review"),
            ("3:15 pm", "3:15 PM", ""),
            ("3:15 PM Standup", "3:15 PM", "Standup"),
            ("10:30 sync", nil, "10:30 sync"),
        ]
        for (label, time, name) in cases {
            let parsed = SessionLabel(parsing: label)
            XCTAssertEqual(parsed.time, time, label)
            XCTAssertEqual(parsed.name, name, label)
        }
        XCTAssertEqual(SessionLabel(time: "9:10 AM", name: "Week in review").text, "9:10 AM · Week in review")
        XCTAssertEqual(SessionLabel(time: "9:10 AM", name: " ").text, "9:10 AM")
        XCTAssertEqual(SessionLabel(time: nil, name: "Week in review").text, "Week in review")
    }

    /// Renaming changes the name and keeps the time; clearing the name leaves the time.
    func testRenamingKeepsTheTime() throws {
        let raw = "# P\n\n## Sessions\n\n### \(formatSessionDate(now)) 9:10 AM\n\nNote\n"
        let named = try XCTUnwrap(renameSessionPreservingFormat(rawText: raw, sessionIndex: 0, label: "Week in review"))
        XCTAssertEqual(try parseNotes(markdown: named).sessions[0].label, "9:10 AM · Week in review")
        let renamed = try XCTUnwrap(renameSessionPreservingFormat(rawText: named, sessionIndex: 0, label: "Planning"))
        XCTAssertEqual(try parseNotes(markdown: renamed).sessions[0].label, "9:10 AM · Planning")
        let cleared = try XCTUnwrap(renameSessionPreservingFormat(rawText: renamed, sessionIndex: 0, label: ""))
        XCTAssertEqual(try parseNotes(markdown: cleared).sessions[0].label, "9:10 AM")

        // A sitting from before times were kept has none to keep.
        let old = "# P\n\n## Sessions\n\n### \(formatSessionDate(now))\n\nNote\n"
        let oldNamed = try XCTUnwrap(renameSessionPreservingFormat(rawText: old, sessionIndex: 0, label: "Planning"))
        XCTAssertEqual(try parseNotes(markdown: oldNamed).sessions[0].label, "Planning")
    }

    /// Forcing skips the window: a warm session is left as it is and a new one leads.
    func testForcingNewStartsASessionInsideTheWindow() throws {
        let session = try XCTUnwrap(currentSessionPreservingFormat(
            rawText: fixture(today: now), lastEdited: now.addingTimeInterval(-10 * 60), now: now,
            forcingNew: true))
        XCTAssertTrue(session.started)
        let sessions = try parseNotes(markdown: session.rawText).sessions
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(sessions[0].label, sessionTimeLabel(now))
        XCTAssertTrue(sessions[1].body.contains("Todo one"))
    }

    /// …but not over an empty one, which is already a new session.
    func testForcingNewStillReusesAnEmptySession() throws {
        let raw = """
        # My Project

        ## Sessions

        ### \(formatSessionDate(now))
        """
        let session = try XCTUnwrap(currentSessionPreservingFormat(
            rawText: raw, lastEdited: now, now: now, forcingNew: true))
        XCTAssertFalse(session.started)
        XCTAssertEqual(try parseNotes(markdown: session.rawText).sessions.count, 1)
    }

    /// No `## Sessions` heading to splice into: nil, so the caller can fall back.
    func testNoSessionsSectionReturnsNil() throws {
        XCTAssertNil(try currentSessionPreservingFormat(rawText: "# Title\n\nNothing here.",
                                                        lastEdited: nil, now: now))
    }

    // MARK: The note path

    /// A note written into a cold project opens the new session rather than joining yesterday's entry.
    func testANoteIntoAColdProjectStartsASession() throws {
        let updated = try XCTUnwrap(appendSessionNotePreservingFormat(
            rawText: fixture(today: now), prose: "Back at it after lunch.",
            lastEdited: now.addingTimeInterval(-2 * 3600), date: now))
        let sessions = try parseNotes(markdown: updated).sessions
        XCTAssertEqual(sessions.count, 2)
        XCTAssertTrue(sessions[0].body.contains("Back at it after lunch."))
        XCTAssertFalse(sessions[1].body.contains("Back at it after lunch."),
                       "The morning's session keeps its own note")
        XCTAssertTrue(sessions[1].body.contains("Something I wrote this morning."))
    }

    /// A note written while the project is warm joins the running log, as it always has.
    func testANoteIntoAWarmProjectJoinsTheLog() throws {
        let updated = try XCTUnwrap(appendSessionNotePreservingFormat(
            rawText: fixture(today: now), prose: "One more thing.",
            lastEdited: now.addingTimeInterval(-5 * 60), date: now))
        let sessions = try parseNotes(markdown: updated).sessions
        XCTAssertEqual(sessions.count, 1)
        XCTAssertTrue(sessions[0].body.contains("Something I wrote this morning."))
        XCTAssertTrue(sessions[0].body.contains("One more thing."))
    }
}

/// Attention keeps a session going, and a session a write starts is headed with when it began
/// (docs/sessions-and-time.md D1, D2).
final class SessionAttentionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_756_000_000)

    private func span(_ project: String, from: TimeInterval, to: TimeInterval) -> AttentionSpan {
        AttentionSpan(project: project, key: project, task: nil, start: now.addingTimeInterval(from),
                      end: now.addingTimeInterval(to), basis: .measured)
    }

    func testNothingOnRecordIsNothing() {
        XCTAssertEqual(SessionAttention(spans: [], project: "W-1", now: now), SessionAttention())
    }

    /// Spans close enough together are one run of attention, begun at the first of them.
    func testARunOfSpansBeganAtItsFirst() {
        let spans = [span("W-1", from: -6 * 3600, to: -5 * 3600),       // two hours before the rest: too long
                     span("W-1", from: -3 * 3600, to: -2 * 3600),
                     span("Other", from: -2 * 3600, to: -1.5 * 3600),
                     span("W-1", from: -1.5 * 3600, to: -60)]
        let attention = SessionAttention(spans: spans, project: "W-1", now: now)
        XCTAssertEqual(attention.lastActive, now.addingTimeInterval(-60))
        XCTAssertEqual(attention.since, now.addingTimeInterval(-3 * 3600))
    }

    /// Attention that ended past the window is history: it says when, but begins nothing now.
    func testColdAttentionHasNoRun() {
        let attention = SessionAttention(spans: [span("W-1", from: -4 * 3600, to: -3 * 3600)],
                                         project: "W-1", now: now)
        XCTAssertEqual(attention.lastActive, now.addingTimeInterval(-3 * 3600))
        XCTAssertNil(attention.since)
    }

    /// Two hours reading with the project focused, then a note: the note starts a session headed with
    /// when the reading began, not when it was written.
    func testAStartedSessionIsHeadedWithWhenAttentionBegan() throws {
        let raw = "# P\n\n## Sessions\n"
        let began = Calendar.current.startOfDay(for: now).addingTimeInterval(9 * 3600 + 10 * 60)
        let writing = began.addingTimeInterval(2 * 3600)
        let session = try XCTUnwrap(SessionAttention.$headingTime.withValue(began) {
            try currentSessionPreservingFormat(rawText: raw, lastEdited: nil, now: writing)
        })
        XCTAssertTrue(session.started)
        let heading = try parseNotes(markdown: session.rawText).sessions[0].label
        XCTAssertEqual(SessionLabel(parsing: heading).time, sessionTimeLabel(began))
    }

    /// New Session, and attention from another day, begin now.
    func testNewSessionAndYesterdaysAttentionBeginNow() throws {
        let raw = "# P\n\n## Sessions\n"
        let yesterday = now.addingTimeInterval(-86_400)
        let fromYesterday = try XCTUnwrap(SessionAttention.$headingTime.withValue(yesterday) {
            try currentSessionPreservingFormat(rawText: raw, lastEdited: nil, now: now)
        })
        XCTAssertEqual(SessionLabel(parsing: try parseNotes(markdown: fromYesterday.rawText).sessions[0].label).time,
                       sessionTimeLabel(now))
        let earlier = now.addingTimeInterval(-3600)
        let forced = try XCTUnwrap(SessionAttention.$headingTime.withValue(earlier) {
            try currentSessionPreservingFormat(rawText: raw, lastEdited: nil, now: now, forcingNew: true)
        })
        XCTAssertEqual(SessionLabel(parsing: try parseNotes(markdown: forced.rawText).sessions[0].label).time,
                       sessionTimeLabel(now))
    }
}

/// End Session's line, and finding it again (docs/sessions-and-time.md C1, D1).
final class SessionLeftOffTests: XCTestCase {
    private func notes(_ markdown: String) throws -> ProjectNotes { try parseNotes(markdown: markdown) }

    func testTheLineIsTrimmedAndOneLine() {
        XCTAssertEqual(sessionNextLine("  Tighten nav labels,\nthen send to Dana "),
                       "next: Tighten nav labels, then send to Dana")
        XCTAssertNil(sessionNextLine("   "))
    }

    /// The newest session with anything in it says where you left off; an empty heading above it
    /// doesn't count, and a later line wins over an earlier one.
    func testTheNewestSessionsLastNextLine() throws {
        let read = try notes("""
        # P

        ## Sessions

        ### Tue, Nov 17, 2026 9:00 AM

        ### Mon, Nov 16, 2026 9:10 AM

        next: an older thought

        - [x] Email Dana

        next: Tighten nav labels, then send to Dana
        """)
        XCTAssertEqual(sessionLeftOff(read),
                       SessionLeftOff(date: "Mon, Nov 16, 2026", text: "Tighten nav labels, then send to Dana"))
    }

    /// A later session without one means you moved on.
    func testALaterSessionWithoutOneShowsNothing() throws {
        let read = try notes("""
        # P

        ## Sessions

        ### Tue, Nov 17, 2026 9:00 AM

        Something else.

        ### Mon, Nov 16, 2026 9:10 AM

        next: Tighten nav labels
        """)
        XCTAssertNil(sessionLeftOff(read))
    }
}
