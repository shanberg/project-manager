import Foundation
import PmLib

/// Whether New Session, landing on a session while a note is open on the card, needs a new editor.
///
/// The note takeover holds its session in `@State` from the moment it is made, so the card only gets a
/// new one when its `.id` changes. Deciding that by *index* was wrong: a session that is started goes in
/// at index 0, which is where the open note was whenever that note was the newest — yesterday's, or
/// today's after the idle window. Same index, so the old editor stayed up, the new heading never showed,
/// and an empty heading is pruned, so "New Session" looked like it did nothing.
///
/// So it is decided by *which session*: the reference to the open note, taken before the write, against
/// the reference to the one landed on, taken after it.
enum CanvasNoteOpening {
    /// `open` is the reference to the note open before New Session (nil for none open, or none that
    /// could be read); `landed` the reference to the session it landed on.
    static func needsNewEditor(open: SessionRef?, landed: SessionRef?) -> Bool {
        guard let open, let landed else { return true }
        return !sameSession(open, landed)
    }

    /// Same date, same place among that date's sessions, same heading. The index is left out on purpose:
    /// it is the thing that moves.
    private static func sameSession(_ a: SessionRef, _ b: SessionRef) -> Bool {
        guard a.date != nil || b.date != nil else { return a.index == b.index && a.digest == b.digest }
        return a.date == b.date && a.ordinal == b.ordinal && a.digest == b.digest
    }
}
