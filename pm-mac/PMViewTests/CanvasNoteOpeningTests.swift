import XCTest
import PmLib
@testable import PMViewTests

/// New Session with a note open on the card: when the card needs a new editor. Driven through the real
/// document writes, because the bug lived in what those do to indices.
final class CanvasNoteOpeningTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_756_000_000)   // Aug 2026, mid-afternoon UTC

    private func doc(_ heading: String, _ body: String = "Something I wrote.") -> String {
        "# P\n\n## Sessions\n\n### \(heading)\n\n\(body)\n"
    }

    private func ref(_ raw: String, at index: Int) throws -> SessionRef {
        let notes = try parseNotes(markdown: raw)
        return SessionRef(session: notes.sessions[index], at: index, in: notes)
    }

    /// The reported bug: yesterday's note open at index 0, New Session starts today's — at index 0 too.
    func testYesterdaysNoteOpenGetsANewEditorForTodaysSession() throws {
        let yesterday = now.addingTimeInterval(-24 * 60 * 60)
        let raw = doc("\(formatSessionDate(yesterday)) 9:10 AM")
        let open = try ref(raw, at: 0)

        let started = try XCTUnwrap(currentSessionPreservingFormat(rawText: raw, lastEdited: yesterday, now: now))
        XCTAssertTrue(started.started)
        XCTAssertEqual(started.sessionIndex, 0, "the index the open note had — what the old check compared")

        let landed = try ref(started.rawText, at: started.sessionIndex)
        XCTAssertTrue(CanvasNoteOpening.needsNewEditor(open: open, landed: landed))
    }

    /// The same at the same index on one day: today's session gone cold, a new one goes in in front.
    func testTodaysColdNoteOpenGetsANewEditorForTheNextSession() throws {
        let earlier = now.addingTimeInterval(-sessionIdleWindow - 60 * 60)
        let raw = doc("\(formatSessionDate(now)) \(sessionTimeLabel(earlier))")
        let open = try ref(raw, at: 0)

        let started = try XCTUnwrap(currentSessionPreservingFormat(rawText: raw, lastEdited: earlier, now: now))
        XCTAssertTrue(started.started)
        XCTAssertEqual(started.sessionIndex, 0)

        let landed = try ref(started.rawText, at: started.sessionIndex)
        XCTAssertTrue(CanvasNoteOpening.needsNewEditor(open: open, landed: landed))
    }

    /// Already in the current session's note, New Session joins it: the editor stays, caret and all.
    func testTheCurrentSessionsNoteOpenKeepsItsEditor() throws {
        let raw = doc("\(formatSessionDate(now)) 9:10 AM")
        let open = try ref(raw, at: 0)

        let joined = try XCTUnwrap(currentSessionPreservingFormat(rawText: raw, lastEdited: now.addingTimeInterval(-60),
                                                                  now: now))
        XCTAssertFalse(joined.started)

        let landed = try ref(joined.rawText, at: joined.sessionIndex)
        XCTAssertFalse(CanvasNoteOpening.needsNewEditor(open: open, landed: landed))
    }

    /// An older note open further down, today's warm session landed on: a different session, a new editor.
    func testAnOlderNoteOpenBelowGetsANewEditor() throws {
        let yesterday = now.addingTimeInterval(-24 * 60 * 60)
        let raw = "# P\n\n## Sessions\n\n### \(formatSessionDate(now)) 9:10 AM\n\nToday.\n\n"
            + "### \(formatSessionDate(yesterday)) 9:10 AM\n\nYesterday.\n"
        let open = try ref(raw, at: 1)

        let joined = try XCTUnwrap(currentSessionPreservingFormat(rawText: raw, lastEdited: now.addingTimeInterval(-60),
                                                                  now: now))
        let landed = try ref(joined.rawText, at: joined.sessionIndex)
        XCTAssertTrue(CanvasNoteOpening.needsNewEditor(open: open, landed: landed))
    }

    func testNothingReadableOpenGetsANewEditor() {
        XCTAssertTrue(CanvasNoteOpening.needsNewEditor(open: nil, landed: SessionRef(index: 0)))
        XCTAssertTrue(CanvasNoteOpening.needsNewEditor(open: SessionRef(index: 0), landed: nil))
    }
}
